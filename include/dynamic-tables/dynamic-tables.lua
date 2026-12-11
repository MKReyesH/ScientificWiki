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

local DELIMITERS_BY_EXTENSION = {
    csv = ",",
    tsv = "tab"
}

local DEFAULT_DELIMITER = "tab"
local DELIMITER_RUNS = {
    tab = "\t+",
    space = " +",
    whitespace = "[ \t]+"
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

-- Resolves the delimiter from the table option or file extension.
local function table_delimiter(src, option)
    local extension = src:match("%.([^./\\]+)$")
    option = option or DELIMITERS_BY_EXTENSION[(extension or ""):lower()] or DEFAULT_DELIMITER
    local run = DELIMITER_RUNS[option]
    if run then return run, true end
    if option == [["\t"]] then return "\t" end

    local delimiter = U.strip_quotes(option)
    if delimiter == "" or delimiter:find('["\r\n]') then
        error(string.format("[%s] %s: invalid delimiter %s", TAG, src, option), 0)
    end
    return delimiter
end

-- Reports a malformed table record at its source line
local function record_error(src, line, message)
    error(string.format("[%s] %s:%d: %s", TAG, src, line, message), 0)
end

-- Yields records and their starting lines, including multiline quoted fields
local function table_records(file, src, delimiter, runs)
    local leading_run = runs and ("^" .. delimiter .. "()")
    local lines = file:lines()
    local line_number = 0

    local function read_line()
        local line = lines()
        if line == nil then return end
        line_number = line_number + 1
        return (line:gsub("\r$", ""))
    end

    local function field_boundary(line, pos)
        local first, last = line:find(delimiter, pos, not runs)
        if first then return first, last + 1 end
        return #line + 1
    end

    local function read_quoted_field(line, pos)
        local chunks, start_line = {}, line_number
        while true do
            local quote = line:find('"', pos, true)
            if not quote then
                chunks[#chunks + 1] = line:sub(pos) .. "\n"
                line = read_line()
                if not line then record_error(src, start_line, "unterminated quoted field") end
                pos = 1
            elseif line:sub(quote + 1, quote + 1) == '"' then
                chunks[#chunks + 1] = line:sub(pos, quote)
                pos = quote + 2
            else
                chunks[#chunks + 1] = line:sub(pos, quote - 1)
                return table.concat(chunks), line, quote + 1
            end
        end
    end

    return function()
        local line, pos
        repeat
            line = read_line()
            if not line then return end
            pos = leading_run and line:match(leading_run) or 1
        until pos <= #line

        local fields, start_line = {}, line_number
        while true do
            local value, boundary, next_pos
            if line:sub(pos, pos) == '"' then
                value, line, pos = read_quoted_field(line, pos + 1)
                boundary, next_pos = field_boundary(line, pos)
                if boundary ~= pos then
                    record_error(src, line_number, "expected a delimiter or end of record after the closing quote")
                end
            else
                boundary, next_pos = field_boundary(line, pos)
                value = line:sub(pos, boundary - 1)
                if value:find('"', 1, true) then
                    record_error(src, line_number, "unexpected double quote in an unquoted field")
                end
            end
            fields[#fields + 1] = value
            if not next_pos or (runs and next_pos > #line) then return fields, start_line end
            pos = next_pos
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

-- Reads one column option, keeping quoted text and parenthesized arguments intact.
local function next_column_option(body)
    local key, value_start = body:match("^([%w_]+)%s*=%s*()")
    local value, rest
    if key then
        local input = body:sub(value_start)
        local quote = input:sub(1, 1)
        if quote == '"' or quote == "'" then
            local quoted, finish = input:match("^(%b" .. quote .. quote .. ")()")
            if quoted then return key, quoted:sub(2, -2), input:sub(finish), true end
            return key
        end
        value, rest = input:match("^([^,]*)(.*)$")
        return key, U.trim(value), rest
    end

    key, value, rest = body:match("^([%w_]+)%s*(%b())(.*)$")
    if key then return key, value:sub(2, -2), rest end

    key, rest = body:match("^([^,]+)(.*)$")
    return U.trim(key), nil, rest
end

-- Parses per-column directives (header, unit conversions, dropdown choices, and formatting tags)
local function parse_column_rule(line)
    local col_idx = tonumber(line:match("^col%a*%s+(%d+)"))
    if not col_idx then return nil end
    local body = U.trim(line:match(":%s*(.*)$") or "")
    local rule = { index = col_idx }

    while body ~= "" do
        local key, value, rest, quoted = next_column_option(body)
        if not rest or (rest ~= "" and not rest:match("^%s*,")) then
            error(string.format("[%s] Invalid column option in '%s'", TAG, line), 0)
        end
        body = U.trim((rest:gsub("^%s*,", "")))
        if key == "header" then
            if value and value ~= "" then rule.header = value end
        elseif key == "prepend" or key == "append" then
            if not quoted then
                error(string.format("[%s] Expected quoted text for %s in '%s'", TAG, key, line), 0)
            end
            rule[key] = value
        elseif key == "units" and value then
            local map, units = {}, {}
            for pair in value:gmatch("[^,]+") do
                local unit, factor = pair:match("^%s*(.-)%s*:%s*([%d%.eE%-%+]+)%s*$")
                factor = tonumber(factor)
                if factor then
                    map[unit] = factor
                    table.insert(units, unit)
                end
            end
            if #units > 0 then
                rule.units = units
                rule.map = map
            end
        elseif key == "dropdown" then
            rule.dropdown = value and parse_dropdown_choices(value, line) or true
        elseif key:match("^dropdown%s*%(") then
            error(string.format("[%s] Invalid dropdown configuration in '%s'", TAG, line), 0)
        elseif key == "unsortable" or key == "sortable" then
            rule.sortable = key == "sortable"
        elseif key == "string" or key == "number" then
            rule.type = key
        elseif key == "latexnum" then
            rule.latexnum = true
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
    elseif rule.latexnum or rule.units then
        rule.type = "number"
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
    elseif key == "delimiter" then opts.delimiter = val
    elseif key == "searchable" then opts.searchable = val ~= "false"
    elseif key == "per-page" then opts.per_page = tonumber(val:match("^[+-]?%d+"))
    elseif key == "sortable" then opts.sortable = val ~= "false"
    end
end

-- Builds the table container and any cells that need document rendering.
local function render_table(opts, columns_meta)
    local file <close> = U.open_data_file(opts.src, SCRIPT_DIR)
    if not file then
        error(string.format("[%s] Error: Cannot open table data file at '%s'. Check file path.", TAG, opts.src))
    end

    local records = table_records(file, opts.src, table_delimiter(opts.src, opts.delimiter))
    local headers = records()
    if not headers then return nil end

    local rows = {}
    for fields, line in records do
        if #fields ~= #headers then
            record_error(opts.src, line, string.format("expected %d fields from the header, found %d", #headers, #fields))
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

    -- Resolve column types and prepare the cells handled by document filters.
    local final_columns_meta = {}
    local inline_fields = {}
    for j = 1, #headers do
        local idx = j - 1
        local col_rule = meta_by_index[idx] or { index = idx }
        local field = "col_" .. idx
        col_rule.field = field

        if not col_rule.type and DEFAULTS.auto_type then
            col_rule.type = auto_detect_column_type(rows, j)
        end

        local render = col_rule.citekey and citation_inlines or col_rule.simbad and simbad_inlines
        if render then
            inline_fields[#inline_fields + 1] = {field = field, render = render, options = col_rule}
        end

        col_rule.math = col_rule.latexnum or U.has_math(col_rule.header or headers[j])
            or U.has_math((col_rule.prepend or "") .. (col_rule.append or ""))
        if not col_rule.math and not render then
            for _, row in ipairs(rows) do
                if U.has_math(row[field]) then
                    col_rule.math = true
                    break
                end
            end
        end
        has_table_math = has_table_math or col_rule.math
        final_columns_meta[j] = col_rule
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
    if #inline_fields == 0 then return table_block end

    local cells = pandoc.Blocks{}
    for row_index, row in ipairs(rows) do
        for _, column in ipairs(inline_fields) do
            local value = row[column.field]
            local options = column.options
            local inlines = value ~= "" and column.render(
                (options.prepend or "") .. value .. (options.append or ""), options
            )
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
