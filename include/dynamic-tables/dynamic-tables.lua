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
    auto_type  = true,
    citekey_separator = ";"
}

local has_dynamic_table = false
local has_table_math = false

-- Converts a citation cell into native Pandoc citations.
local function citation_inlines(raw, options)
    local separator = options.citekey
    local inlines = pandoc.Inlines{}
    local pos = 1
    repeat
        local first, last = raw:find(separator, pos, true)
        local key = U.trim(raw:sub(pos, first and first - 1 or #raw))
        if key:match("^[^%s@%[%]]+$") and key ~= "*" then
            if #inlines > 0 then inlines:extend({pandoc.Str(","), pandoc.Space()}) end
            inlines:insert(pandoc.Cite({pandoc.Str("[@" .. key .. "]")}, {
                pandoc.Citation(key, "NormalCitation")
            }))
        end
        pos = last and last + 1
    until not pos
    if #inlines == 0 then return end
    return inlines
end

-- Marks the source name with the same span authors use in prose.
local function simbad_inlines(raw)
    if not raw:find("%S") then return end
    return {pandoc.Span({pandoc.Str(raw)}, pandoc.Attr("", {"simbad"}))}
end

-- Infers numeric vs string column type from non-empty cell values
local function auto_detect_column_type(rows, col_index)
    local has_numeric = false
    for _, r in ipairs(rows) do
        local val = U.trim(r[col_index])
        if val ~= "" then
            if not tonumber(val) then return "string" end
            has_numeric = true
        end
    end
    return has_numeric and "number" or "string"
end

-- Parses named filter choices and their alternative match values
local function parse_filter_choices(body, line)
    local choices = {}
    local message = string.format("[%s] Expected filter(Label: value | alternative, ...) in '%s'", TAG, line)
    for choice in (body .. ","):gmatch("(.-),") do
        local label, raw_values = choice:match("^(.-):(.*)$")
        label = U.trim(label)
        assert(label ~= "", message)
        local values = {}
        for raw in (raw_values .. "|"):gmatch("(.-)|") do
            local value = U.trim(raw)
            assert(value ~= "", message)
            values[#values + 1] = value
        end
        choices[#choices + 1] = { label = label, values = values }
    end
    return choices
end

-- Reads one column option, keeping quoted text and parenthesized arguments intact.
local function next_column_option(body)
    local key, value_start = body:match("^([%w_]+)%s*=%s*()")
    local value, rest
    if key then
        local input = body:sub(value_start)
        local quote = input:sub(1, 1)
        if quote == '"' or quote == "'" then
            local quoted, finish = input:match("^(%b" .. quote .. quote .. ")()")
            if quoted then return key, quoted:sub(2, -2), input:sub(finish), true, true end
            return key
        end
        local depth = 0
        for pos, char in input:gmatch("()([(),])") do
            if char == "," and depth == 0 then
                return key, U.trim(input:sub(1, pos - 1)), input:sub(pos), false, true
            elseif char == "(" then
                depth = depth + 1
            elseif char == ")" then
                depth = depth - 1
            end
        end
        return key, U.trim(input), "", false, true
    end

    key, value, rest = body:match("^([%w_]+)%s*(%b())(.*)$")
    if key then return key, value:sub(2, -2), rest end

    key, rest = body:match("^([^,]+)(.*)$")
    return U.trim(key), nil, rest
end

-- Parses per-column directives
local function parse_column_rule(line)
    local col_idx = tonumber(line:match("^col%a*%s+(%d+)"))
    if not col_idx then return nil end
    local body = U.trim(line:match(":%s*(.*)$") or "")
    local rule = { index = col_idx }

    while body ~= "" do
        local key, value, rest, quoted, assignment = next_column_option(body)
        if not rest or (rest ~= "" and not rest:match("^%s*,")) then
            error(string.format("[%s] Invalid column option in '%s'", TAG, line), 0)
        end
        body = U.trim((rest:gsub("^%s*,", "")))
        if key == "value" then
            if not assignment or value == "" then
                error(string.format("[%s] Expected value=expression in '%s'", TAG, line), 0)
            end
            rule.value = value
            rule.value_is_text = quoted
        elseif key == "header" then
            if value and value ~= "" then rule.header = value end
        elseif key == "display" then
            if not quoted then
                error(string.format("[%s] Expected quoted text for %s in '%s'", TAG, key, line), 0)
            end
            rule[key] = value
        elseif key == "units" or key:match("^units%s*%(") then
            assert(value and not assignment,
                string.format("[%s] Expected units(Unit: factor, ...) in '%s'", TAG, line))
            local map, units = {}, {}
            for pair in (value .. ","):gmatch("(.-),") do
                local unit, factor = pair:match("^(.-):(.*)$")
                unit = U.trim(unit)
                factor = tonumber(factor)
                assert(unit ~= "" and factor and factor > 0 and factor < math.huge,
                    string.format("[%s] Expected a unit label and a finite positive factor for '%s' in '%s'",
                        TAG, U.trim(pair), line))
                map[unit] = factor
                table.insert(units, unit)
            end
            rule.units = units
            rule.map = map
        elseif key == "filter" or key:match("^filter%s*%(") then
            assert(key == "filter" and not assignment,
                string.format("[%s] Invalid filter configuration in '%s'", TAG, line))
            rule.filter = value and parse_filter_choices(value, line) or true
        elseif key == "unsortable" or key == "sortable" then
            rule.sortable = key == "sortable"
        elseif key == "string" or key == "number" then
            rule.type = key
        elseif key == "citekey" or key == "inspire" then
            local separator = DEFAULTS.citekey_separator
            if value then
                local argument = value:match('^%s*separator%s*:%s*(%b"")%s*$')
                    or value:match("^%s*separator%s*:%s*(%b'')%s*$")
                separator = U.strip_quotes(argument)
                if not separator or separator == "" then
                    error(string.format([=[[%s] Expected citekey(separator: "...") in '%s']=], TAG, line), 0)
                end
            end
            rule.citekey = separator
        elseif key:match("^citekey%s*%(") then
            error(string.format("[%s] Invalid citekey configuration in '%s'", TAG, line), 0)
        elseif key == "simbad" then
            rule.simbad = true
        end
    end

    if rule.citekey or rule.simbad then
        rule.type = "string"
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
    elseif key == "delimiter" or key == "comment" or key == "header" then opts[key] = val
    elseif key == "searchable" then opts.searchable = val ~= "false"
    elseif key == "per-page" then opts.per_page = tonumber(val:match("^[+-]?%d+"))
    elseif key == "sortable" then opts.sortable = val ~= "false"
    end
end

-- Substitutes source fields into a quoted value before catalog lookup.
local function text_value_reader(template, width, context)
    local sources = {}
    for name in template:gmatch("{(c%d+)}") do
        local index = tonumber(name:sub(2))
        if index >= width or name ~= "c" .. index then
            error(context .. " refers to a missing source column " .. name, 0)
        end
        sources[name] = index + 1
    end
    return function(fields)
        local missing = false
        local text = template:gsub("{(c%d+)}", function(name)
            local value = fields[sources[name]]
            if value == "" then missing = true end
            return value
        end)
        return missing and "" or text
    end
end

-- Builds the table container and any cells that need document rendering.
local function render_table(opts, columns_meta)
    local records, file <close> = U.open_data_records(opts, SCRIPT_DIR, TAG, "first")
    local source_headers, source_rows = nil, pandoc.List{}
    for fields, _, is_header in records do
        if is_header then
            source_headers = fields
        else
            if not source_headers then
                source_headers = {}
                for j = 1, #fields do source_headers[j] = "c" .. (j - 1) end
            end
            source_rows[#source_rows + 1] = fields
        end
    end
    if not source_headers then return end

    has_dynamic_table = true

    local width = #source_headers
    local output_width = width
    local meta_by_index = {}
    for _, rule in ipairs(columns_meta or {}) do
        meta_by_index[rule.index] = rule
        output_width = math.max(output_width, rule.index + 1)
    end

    -- Maps each output column to a source field or a numeric expression.
    local headers, final_columns_meta, value_readers, inline_fields = {}, {}, {}, {}
    local has_formula = false
    for j = 1, output_width do
        local idx = j - 1
        local col_rule = meta_by_index[idx] or { index = idx }
        local field = "col_" .. idx
        col_rule.field = field

        if j > width and not col_rule.value then
            error(string.format("[%s] %s: col %d needs value=... beyond the source columns", TAG, opts.src, idx), 0)
        end
        local value = col_rule.value or "c" .. idx
        local context = string.format("[%s] %s: col %d", TAG, opts.src, idx)
        local source_index = tonumber(value:match("^c(%d+)$"))
        if col_rule.value_is_text then
            value_readers[j] = text_value_reader(value, width, context)
            headers[j] = source_headers[j] or value
            col_rule.type = col_rule.type or "string"
        elseif source_index and value == "c" .. source_index then
            local source = source_index + 1
            if not source_headers[source] then
                error(context .. " refers to a missing source column " .. value, 0)
            end
            headers[j] = source_headers[source]
            value_readers[j] = function(fields) return fields[source] end
            if not col_rule.type and DEFAULTS.auto_type then
                col_rule.type = auto_detect_column_type(source_rows, source)
            end
        else
            if col_rule.type == "string" or col_rule.citekey or col_rule.simbad then
                error(context .. " uses a numeric expression with a text column option", 0)
            end
            col_rule.formula = value
            col_rule.type = "number"
            headers[j] = value
            has_formula = true
        end
        assert(not col_rule.units or col_rule.type == "number",
            context .. " requires a numeric column for units(...)")
        col_rule.value = nil
        col_rule.value_is_text = nil

        local render = col_rule.citekey and citation_inlines or col_rule.simbad and simbad_inlines
        if render then
            inline_fields[#inline_fields + 1] = {field = field, render = render, options = col_rule}
        end

        col_rule.math = U.has_math(col_rule.header or headers[j]) or U.has_math(col_rule.display)
        has_table_math = has_table_math or col_rule.math
        final_columns_meta[j] = col_rule
    end

    local rows = pandoc.List{}
    for i, fields in ipairs(source_rows) do
        local row = {id = i - 1}
        for j, read_value in pairs(value_readers) do
            local column = final_columns_meta[j]
            local value = read_value(fields)
            row[column.field] = value
            if not column.math and not (column.citekey or column.simbad) and U.has_math(value) then
                column.math = true
                has_table_math = true
            end
        end
        rows[i] = row
    end

    local formula_inputs = ""
    if has_formula then
        formula_inputs = ' data-formula-inputs="' ..
            U.html_escape(pandoc.json.encode({ width = width, rows = source_rows })) .. '"'
    end

    local html = string.format(
        '<div class="tabulator-container-wrap" data-headers="%s" data-rows="%s" data-columns="%s" data-searchable="%s" data-perpage="%s" data-sortable="%s"%s></div>',
        U.html_escape(pandoc.json.encode(headers)),
        U.html_escape(pandoc.json.encode(rows)),
        U.html_escape(pandoc.json.encode(final_columns_meta)),
        tostring(opts.searchable),
        tostring(opts.per_page),
        tostring(opts.sortable),
        formula_inputs
    )

    local table_block = pandoc.RawBlock("html", html)
    if #inline_fields == 0 then return table_block end

    local cells = pandoc.Blocks{}
    for row_index, row in ipairs(rows) do
        for _, column in ipairs(inline_fields) do
            local value = row[column.field]
            local options = column.options
            local inlines = value ~= "" and column.render(value, options)
            if inlines then
                local id = (row_index - 1) .. "-" .. column.field
                local attr = pandoc.Attr("", {}, {["data-table-cell"] = id})
                cells:insert(pandoc.Div({pandoc.Plain(inlines)}, attr))
            end
        end
    end
    if #cells == 0 then return table_block end

    local rendered_cells = pandoc.Div(cells, pandoc.Attr("", {"dynamic-table-rendered-cells"}, {hidden = "hidden"}))
    return {table_block, rendered_cells}
end

-- Pandoc filter hook for shorthand '!dynamic-table: path' paragraphs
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

-- Registers the table's client assets.
function Pandoc(doc)
    if not has_dynamic_table then return doc end

    if has_table_math then U.ensure_quarto_math(doc) end
    U.inject_widget(doc, "dynamic-tables", SCRIPT_DIR, {
        shared = true,
        head = '<link rel="stylesheet" href="https://unpkg.com/tabulator-tables@5.5.2/dist/css/tabulator.min.css">',
        body_prefix = '<script src="https://unpkg.com/tabulator-tables@5.5.2/dist/js/tabulator.min.js"></script>'
    })
    has_dynamic_table = false
    has_table_math = false
    return doc
end
