-- =============================================================================
-- SIMBAD Fetching Lua Filter
-- =============================================================================

local SCRIPT_DIR = PANDOC_SCRIPT_FILE:match("(.*[/\\])") or ""
local U = dofile(SCRIPT_DIR .. "../shared-utils.lua")

local TAG = "simbad-fetching.lua"
local SIMBAD_URL = "https://simbad.cfa.harvard.edu/simbad"
local SKY_CUTOUT_API = "https://alasky.cds.unistra.fr/hips-image-services/hips2fits"
local SKY_CUTOUT_QUERY = "?hips=CDS%2FP%2FDSS2%2Fcolor&width=480&height=240&projection=TAN&fov=0.25&format=jpg"
local CACHE_FILE = "simbad.json"
local THUMBNAIL_DIR = "thumbnails"
local SIMBAD_FIELD_ORDER = {
    "main_id", "names", "url", "otype", "object_type",
    "ra_deg", "dec_deg", "redshift", "distance", "distance_unit", "update_date"
}

-- Saves a survey cutout when a SIMBAD object first enters the cache.
local function save_simbad_thumbnail(oid, object)
    local name = THUMBNAIL_DIR .. "/" .. oid .. ".jpg"
    local path = U.persistent_path(name)
    if not path or type(object.ra_deg) ~= "number" or type(object.dec_deg) ~= "number"
        or pandoc.path.exists(path, "file") then return end

    local query = SKY_CUTOUT_QUERY .. string.format("&ra=%.10f&dec=%.10f", object.ra_deg, object.dec_deg)
    local ok, _, jpeg = pcall(pandoc.mediabag.fetch, SKY_CUTOUT_API .. query)
    if not ok or not jpeg or jpeg:sub(1, 3) ~= string.char(255, 216, 255) then
        io.stderr:write(string.format("[%s] Warning: Could not download the sky thumbnail for %s.\n", TAG, object.main_id))
        return
    end

    pandoc.system.make_directory(pandoc.path.directory(path), true)
    U.write_build_file(name, jpeg)
end

-- Queries exact catalog identifiers and their NAME aliases in a single TAP batch.
local function fetch_simbad_batch(names, objects)
    local identifiers, labels = {}, {}
    for _, name in ipairs(names) do
        local aliases = { name }
        if not name:match("^NAME ") then aliases[#aliases + 1] = "NAME " .. name end
        for _, alias in ipairs(aliases) do
            if not labels[alias] then
                labels[alias] = {}
                identifiers[#identifiers + 1] = "'" .. alias:gsub("'", "''") .. "'"
            end
            table.insert(labels[alias], name)
        end
    end

    local query = [[SELECT i.id, b.oid, b.main_id, b.otype, b.ra, b.dec, b.rvz_redshift,
                            t.description, b.update_date, d.dist, d.unit, d.mespos AS distance_position
                     FROM ident AS i JOIN basic AS b ON i.oidref = b.oid
                     LEFT JOIN otypedef AS t ON b.otype = t.otype
                     LEFT JOIN mesDistance AS d ON b.oid = d.oidref AND d.dist IS NOT NULL AND d.unit <> ''
                     WHERE i.id IN (]] .. table.concat(identifiers, ", ") .. ") ORDER BY distance_position"
    local url = SIMBAD_URL .. "/sim-tap/sync?REQUEST=doQuery&LANG=ADQL&FORMAT=json&QUERY=" .. U.url_encode(query)
    local ok, _, body = pcall(pandoc.mediabag.fetch, url)
    if not ok or not body then return end
    local decoded, result = pcall(pandoc.json.decode, body)
    if not decoded or type(result) ~= "table" or type(result.data) ~= "table" then return end

    local matches, ambiguous, fetched = {}, {}, {}
    for _, row in ipairs(result.data) do
        local oid, main_id = math.tointeger(row[2]), row[3]
        if labels[row[1]] and oid and type(main_id) == "string" and main_id:find("%S") then
            local key = tostring(oid)
            if not objects[key] and not fetched[key] then
                fetched[key] = {
                    main_id = main_id,
                    names = {},
                    url = SIMBAD_URL .. "/sim-id?Ident=" .. U.url_encode(main_id),
                    otype = row[4],
                    object_type = row[8],
                    ra_deg = row[5],
                    dec_deg = row[6],
                    redshift = row[7],
                    distance = row[10],
                    distance_unit = type(row[11]) == "string" and U.trim(row[11]) or row[11],
                    update_date = row[9]
                }
            end
            for _, name in ipairs(labels[row[1]]) do
                if matches[name] and matches[name] ~= key then ambiguous[name] = true end
                matches[name] = key
            end
        end
    end
    for name, oid in pairs(matches) do
        if ambiguous[name] then
            matches[name] = nil
        else
            if not objects[oid] then
                objects[oid] = fetched[oid]
                save_simbad_thumbnail(oid, objects[oid])
            end
        end
    end
    return matches
end

-- Groups the names used on this page under their SIMBAD objects.
local function group_simbad_objects(names, by_name, objects)
    local page_objects = {}
    for _, name in ipairs(names) do
        local oid = by_name[name]
        if oid then
            local object = page_objects[oid]
            if not object then
                object = {}
                for key, value in pairs(objects[oid]) do object[key] = value end
                local thumbnail = THUMBNAIL_DIR .. "/" .. oid .. ".jpg"
                local path = U.persistent_path(thumbnail)
                if path and pandoc.path.exists(path, "file") then
                    object.thumbnail = pandoc.path.join({ quarto.project.offset, "persistent", thumbnail }):gsub("\\", "/")
                end
                object.names = {}
                page_objects[oid] = object
            end
            table.insert(object.names, name)
        end
    end
    return page_objects
end

-- Writes each record's fields in the same order.
local function write_simbad_objects(objects)
    local sort_fields = [[
        to_entries | sort_by(.key) | map(.value |= (
            to_entries | sort_by(.key as $key | ($fields | index($key) // length), .key) | from_entries
        )) | from_entries
    ]]
    local args = {"--argjson", "fields", pandoc.json.encode(SIMBAD_FIELD_ORDER), sort_fields}
    U.write_build_file(CACHE_FILE, pandoc.pipe("jq", args, pandoc.json.encode(objects)))
end

local function load_simbad_objects(names, checked)
    local saved = U.read_build_file(CACHE_FILE)
    local objects = saved and pandoc.json.decode(saved) or {}
    local by_name = {}
    for oid, object in pairs(objects) do
        if type(object.names) ~= "table" then
            error("[" .. TAG .. "] The SIMBAD cache uses the old format. "
                .. "Delete persistent/simbad.json from gh-pages and deploy again.", 0)
        end
        for _, name in ipairs(object.names) do by_name[name] = oid end
    end

    local updated, attempted = U.update_catalog(names, by_name, checked, function(batch)
        return fetch_simbad_batch(batch, objects)
    end, TAG)
    for _, name in ipairs(updated) do
        table.insert(objects[by_name[name]].names, name)
    end
    if U.persistent_path(CACHE_FILE) and #updated > 0 then write_simbad_objects(objects) end
    return {objects = group_simbad_objects(names, by_name, objects), by_name = by_name}, attempted
end

local function source_name(span)
    if span.classes:includes("simbad") then
        local name = U.trim(pandoc.utils.stringify(span.content))
        if name ~= "" then return name end
    end
end

-- Resolves all marked sources on the page before HTML is written.
local function resolve_sources(doc)
    if doc.meta["simbad-fetching"] ~= true then return end
    if not quarto.doc.is_format("html") then return end

    local names, seen = {}, {}
    doc:walk({Span = function(span)
        local name = source_name(span)
        if name and not seen[name] then
            names[#names + 1] = name
            seen[name] = true
        end
    end})
    if #names == 0 then return end

    local sources = U.with_catalog_checks("simbad", function(checked)
        return load_simbad_objects(names, checked)
    end)
    if not next(sources.objects) then return end

    doc = doc:walk({Span = function(span)
        local name = source_name(span)
        local oid = name and sources.by_name[name]
        if not oid then return end
        local object = sources.objects[oid]
        local link = pandoc.Link(span.content, object.url, "", span.attr)
        link.attributes["data-simbad-oid"] = oid
        return link
    end})

    local json = pandoc.json.encode(sources.objects):gsub("<", "\\u003c")
    U.inject_widget(doc, "simbad-fetching", SCRIPT_DIR, {
        body_prefix = '<script type="application/json" id="simbad-objects">' .. json .. '</script>'
    })
    return doc
end

return {{Pandoc = resolve_sources}}
