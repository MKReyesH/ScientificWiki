-- =============================================================================
-- Dynamic Tables Lua Filter
-- =============================================================================

local TAG = "dynamic-tables.lua"
local SCRIPT_DIR = (PANDOC_SCRIPT_FILE and PANDOC_SCRIPT_FILE:match("(.*[/\\])")) or ""

local U
do
    local orig_path = package.path
    package.path = SCRIPT_DIR .. "../?.lua;" .. orig_path
    local ok, mod = pcall(require, "shared-utils")
    package.path = orig_path
    if not ok then
        error(string.format("[%s] Error: Required module 'shared-utils.lua' not found: %s", TAG, tostring(mod)))
    end
    U = mod
end

local DEFAULTS = {
    searchable = true,
    sortable   = true,
    per_page   = 15,
    auto_type  = true
}

local SIMBAD_URL = "https://simbad.cfa.harvard.edu/simbad"
local SKY_CUTOUT_API = "https://alasky.cds.unistra.fr/hips-image-services/hips2fits"
local SKY_CUTOUT_QUERY = "?hips=CDS%2FP%2FDSS2%2Fcolor&width=480&height=240&projection=TAN&fov=0.25&format=jpg"
local THUMBNAIL_DIR = "thumbnails"
local SIMBAD_FIELD_ORDER = {
    "main_id", "names", "url", "otype", "object_type",
    "ra_deg", "dec_deg", "redshift", "distance", "distance_unit", "update_date"
}

local has_dynamic_table = false
local has_table_math = false
local simbad_names = {}

-- Converts a CSV citation cell into native Pandoc citations.
local function citation_cell(raw, id)
    local inlines = pandoc.Inlines{}
    for token in raw:gmatch("[^,;]+") do
        local key = U.trim(token)
        if key:match("^[^%s@%[%]]+$") and key ~= "*" then
            if #inlines > 0 then inlines:extend({pandoc.Str(","), pandoc.Space()}) end
            inlines:insert(pandoc.Cite({pandoc.Str("[@" .. key .. "]")}, {
                pandoc.Citation(key, "NormalCitation")
            }))
        end
    end
    if #inlines == 0 then return end
    return pandoc.Div({pandoc.Plain(inlines)}, pandoc.Attr("", {}, {["data-citation-cell"] = id}))
end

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
    U.write_build_file("simbad.json", pandoc.pipe("jq", args, pandoc.json.encode(objects)))
end

local function load_simbad_objects(names, checked)
    local saved = U.read_build_file("simbad.json")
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
    if U.persistent_path("simbad.json") and #updated > 0 then write_simbad_objects(objects) end
    return group_simbad_objects(names, by_name, objects), attempted
end

-- Reports a malformed CSV record at its source line
local function csv_error(src, line, message)
    error(string.format("[%s] %s:%d: %s", TAG, src, line, message), 0)
end

-- Yields CSV records and their starting lines, including multiline quoted fields
local function csv_records(file, src)
    local lines = file:lines()
    local line_number = 0
    local function read_line()
        local line = lines()
        if line == nil then return end
        line_number = line_number + 1
        return (line:gsub("\r$", ""))
    end

    local function read_quoted_field(line, pos)
        local chunks, start_line = {}, line_number
        while true do
            local quote = line:find('"', pos, true)
            if not quote then
                chunks[#chunks + 1] = line:sub(pos) .. "\n"
                line = read_line()
                if not line then csv_error(src, start_line, "unterminated quoted field") end
                pos = 1
            elseif line:sub(quote + 1, quote + 1) == '"' then
                chunks[#chunks + 1] = line:sub(pos, quote)
                pos = quote + 2
            else
                chunks[#chunks + 1] = line:sub(pos, quote - 1)
                pos = line:match("^[ \t]*()", quote + 1)
                if pos <= #line and line:sub(pos, pos) ~= "," then
                    csv_error(src, line_number, "expected a comma or end of record after the closing quote")
                end
                return table.concat(chunks), line, pos
            end
        end
    end

    return function()
        local line
        repeat line = read_line() until not line or line:match("%S")
        if not line then return end

        local fields, pos, start_line = {}, 1, line_number
        while true do
            local value
            local quoted_start = line:match('^[ \t]*"()', pos)
            if quoted_start then
                value, line, pos = read_quoted_field(line, quoted_start)
            else
                local comma = line:find(",", pos, true) or #line + 1
                value = line:sub(pos, comma - 1)
                if value:find('"', 1, true) then
                    csv_error(src, line_number, "unexpected double quote in an unquoted field")
                end
                value = U.trim(value)
                pos = comma
            end
            fields[#fields + 1] = value
            if pos > #line then return fields, start_line end
            pos = pos + 1
        end
    end
end

-- Infers numeric vs string column type from non-empty cell values
local function auto_detect_column_type(rows, col_index)
    local has_numeric = false
    for _, r in ipairs(rows) do
        local val = U.trim(r["col_" .. tostring(col_index - 1)] or "")
        if val ~= "" then
            if not tonumber(val) then return "string" end
            has_numeric = true
        end
    end
    return has_numeric and "number" or "string"
end

-- Parses named dropdown choices and their alternative match values
local function parse_dropdown_choices(body, line)
    local choices = {}
    local function invalid()
        error(string.format("[%s] Expected dropdown(Label: value | alternative, ...) in '%s'", TAG, line), 0)
    end
    for choice in (body .. ","):gmatch("(.-),") do
        local label, raw_values = choice:match("^(.-):(.*)$")
        label = U.trim(label)
        if label == "" then invalid() end
        local values = {}
        for raw in (raw_values .. "|"):gmatch("(.-)|") do
            local value = U.trim(raw)
            if value == "" then invalid() end
            values[#values + 1] = value
        end
        choices[#choices + 1] = { label = label, values = values }
    end
    return choices
end

-- Parses per-column directives (header, unit conversions, dropdown choices, and formatting tags)
local function parse_column_rule(line)
    local col_idx = tonumber(line:match("^col%a*%s+(%d+)"))
    if not col_idx then return nil end
    local body = U.trim(line:match(":%s*(.*)$") or "")
    local rule = { index = col_idx }

    -- A quoted header can contain commas. Remove its entire option before splitting tags.
    local first, last, header = body:find('header%s*=%s*(%b"")%s*,?')
    if not first then
        first, last, header = body:find("header%s*=%s*(%b'')%s*,?")
    end
    if not first then
        first, last, header = body:find("header%s*=%s*([^,]*),?")
    end
    if first then
        local title = U.strip_quotes(U.trim(header))
        if title ~= "" then rule.header = title end
        body = body:sub(1, first - 1) .. body:sub(last + 1)
    end

    -- Extract unit conversion map
    local units_str = body:match("units%((.-)%)")
    if units_str then
        local map, units = {}, {}
        for pair in units_str:gmatch("[^,]+") do
            local u, f = pair:match("^%s*(.-)%s*:%s*([%d%.eE%-%+]+)%s*$")
            if u and f then map[u] = tonumber(f); table.insert(units, u) end
        end
        rule.units = units
        rule.map = map
        rule.type = "number"
        body = body:gsub("units%((.-)%)", "")
    end

    local dropdown_start, dropdown_end, dropdown = body:find("%f[%w]dropdown%s*(%b())")
    if dropdown then
        rule.dropdown = parse_dropdown_choices(dropdown:sub(2, -2), line)
        body = body:sub(1, dropdown_start - 1) .. body:sub(dropdown_end + 1)
    end
    if body:find("%f[%w]dropdown%s*%(") then
        error(string.format("[%s] Invalid dropdown configuration in '%s'", TAG, line), 0)
    end

    for tag in body:gmatch("[^,]+") do
        tag = U.trim(tag)
        if tag == "unsortable" then
            rule.sortable = false
        elseif tag == "sortable" then
            rule.sortable = true
        elseif tag == "dropdown" then
            rule.dropdown = rule.dropdown or true
        elseif tag == "string" then
            rule.type = "string"
        elseif tag == "number" then
            rule.type = "number"
        elseif tag == "latex" then
            rule.latex = true
        elseif tag == "latexnum" then
            rule.latexnum = true
            rule.latex = true
            rule.type = "number"
        elseif tag == "citekey" or tag == "inspire" or tag == "simbad" then
            rule[tag == "inspire" and "citekey" or tag] = true
            rule.type = "string"
        end
    end

    return rule
end

-- Creates default table configuration options
local function default_table_options()
    return {
        searchable  = DEFAULTS.searchable,
        per_page    = DEFAULTS.per_page,
        sortable    = DEFAULTS.sortable
    }
end

-- Applies a key-value option to a table options object
local function apply_table_option(opts, key, val)
    key = U.trim(key):lower()
    val = U.trim(val)
    if val == "" then return end
    if key == "src" then opts.src = val
    elseif key == "searchable" then opts.searchable = val ~= "false"
    elseif key == "per-page" then opts.per_page = tonumber(val:match("^[+-]?%d+"))
    elseif key == "sortable" then opts.sortable = val ~= "false"
    end
end

-- Builds the HTML mount container and optional citation bank for a CSV table
local function render_table(opts, columns_meta)
    local file <close> = U.open_data_file(opts.src, SCRIPT_DIR)
    if not file then
        error(string.format("[%s] Error: Cannot open CSV file at '%s'. Check file path.", TAG, opts.src))
    end

    local records = csv_records(file, opts.src)
    local headers = records()
    if not headers then return nil end

    local rows = {}
    for fields, line in records do
        if #fields ~= #headers then
            csv_error(opts.src, line, string.format("expected %d fields from the header, found %d", #headers, #fields))
        end
        local row = {id = #rows}
        for j, value in ipairs(fields) do
            row["col_" .. tostring(j - 1)] = value
        end
        rows[#rows + 1] = row
    end

    has_dynamic_table = true

    local meta_by_index = {}
    for _, m in ipairs(columns_meta or {}) do meta_by_index[m.index] = m end

    -- Resolve column types and collect catalog identifiers
    local citation_fields = {}
    local final_columns_meta = {}
    for j = 1, #headers do
        local idx = j - 1
        local col_rule = meta_by_index[idx] or { index = idx }

        if not col_rule.type and DEFAULTS.auto_type then
            col_rule.type = auto_detect_column_type(rows, j)
        end

        has_table_math = has_table_math or col_rule.latex == true

        local field = "col_" .. tostring(idx)
        if col_rule.citekey then
            table.insert(citation_fields, field)
        elseif col_rule.simbad then
            for _, row in ipairs(rows) do
                local name = row[field]
                if name:find("%S") then simbad_names[name] = true end
            end
        end

        table.insert(final_columns_meta, col_rule)
    end

    local html = string.format(
        '<div class="tabulator-container-wrap" data-headers="%s" data-rows="%s" data-columns="%s" data-searchable="%s" data-perpage="%s" data-sortable="%s"></div>',
        U.html_escape(pandoc.json.encode(headers)),
        U.html_escape(pandoc.json.encode(rows)),
        U.html_escape(pandoc.json.encode(final_columns_meta)),
        tostring(opts.searchable),
        tostring(opts.per_page),
        tostring(opts.sortable)
    )

    local table_block = pandoc.RawBlock("html", html)
    if #citation_fields == 0 then return table_block end

    local cells = pandoc.Blocks{}
    for row_index, row in ipairs(rows) do
        for _, field in ipairs(citation_fields) do
            local cell = citation_cell(row[field], (row_index - 1) .. "-" .. field)
            if cell then cells:insert(cell) end
        end
    end
    if #cells == 0 then return table_block end

    local citations = pandoc.Div(cells, pandoc.Attr("", {"dynamic-table-citations"}, {hidden = "hidden"}))
    return {table_block, citations}
end

-- Pandoc filter hook for shorthand '!dynamic-table: path.csv' paragraphs
function Para(p)
    local src = U.directive(p, "dynamic-table")
    if not src then return nil end
    local opts = default_table_options()
    opts.src = src
    return render_table(opts, {})
end

-- Pandoc filter hook for literal table configuration blocks.
function CodeBlock(el)
    if not el.classes:includes("dynamic-table") then return nil end
    local opts = default_table_options()
    local columns_meta = {}

    for k, v in pairs(el.attributes) do
        apply_table_option(opts, k, v)
    end

    for _, line in ipairs(U.literal_lines(el.text)) do
        if not line:match("^#") then
            local key, val = line:match("^([%w_%-]+):%s*(.*)$")
            if key and val then
                apply_table_option(opts, key, val)
            elseif line:lower():match("^col") then
                local col_rule = parse_column_rule(line)
                if col_rule then table.insert(columns_meta, col_rule) end
            end
        end
    end

    return (opts.src and opts.src ~= "") and render_table(opts, columns_meta) or nil
end

-- Resolves SIMBAD sources and injects the shared client assets.
function Pandoc(doc)
    if not has_dynamic_table then return doc end

    local body_prefix = '<script src="https://unpkg.com/tabulator-tables@5.5.2/dist/js/tabulator.min.js"></script>'
    if next(simbad_names) then
        local names = {}
        for name in pairs(simbad_names) do names[#names + 1] = name end
        table.sort(names)
        local objects = U.with_catalog_checks("simbad", function(checked)
            return load_simbad_objects(names, checked)
        end)
        if next(objects) then
            local json = pandoc.json.encode(objects):gsub("<", "\\u003c")
            body_prefix = body_prefix .. '\n<script type="application/json" id="dynamic-table-simbad-objects">'
                .. json .. '</script>'
        end
        simbad_names = {}
    end
    if has_table_math then U.ensure_quarto_math(doc) end
    U.inject_widget(doc, "dynamic-tables", SCRIPT_DIR, {
        shared = true,
        head = '<link rel="stylesheet" href="https://unpkg.com/tabulator-tables@5.5.2/dist/css/tabulator.min.css">',
        body_prefix = body_prefix
    })
    has_dynamic_table = false
    has_table_math = false
    return doc
end
