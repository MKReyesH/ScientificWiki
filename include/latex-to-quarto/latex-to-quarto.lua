-- =============================================================================
-- LaTeX to Quarto Pandoc Lua Filter
-- =============================================================================

local MATH_ENVIRONMENTS = {
    equation = false,
    split    = "split",
    align    = "aligned",
    gather   = "gathered"
}

local function reference_id(label, prefix)
    local id = label:gsub(":", "-")
    if prefix and not id:match("^" .. prefix .. "%-") then
        return prefix .. "-" .. id
    end
    return id
end

-- Maps LaTeX references to Quarto cross-references.
local function convert_reference(el)
    local command, label = el.text:match("^\\(%a+){([^}]+)}$")
    if command ~= "ref" and command ~= "eqref" then return end

    local equation = command == "eqref"
    local id = reference_id(label, equation and "eq" or nil)
    local cite = pandoc.Cite({pandoc.Str("[-@" .. id .. "]")}, {
        pandoc.Citation(id, "SuppressAuthor")
    })
    if equation then return {pandoc.Str("("), cite, pandoc.Str(")")} end
    return cite
end

-- Converts a supported environment to display math with a Quarto equation label.
local function convert_equation(text)
    local environment, content = text:match("^%s*\\begin{(%a+%*?)}(.*)\\end{%1}%s*$")
    if not environment then return end
    local inner = MATH_ENVIRONMENTS[environment:gsub("%*$", "")]
    if inner == nil then return end

    local id
    content = content:gsub("\\label{([^}]+)}", function(label)
        id = id or reference_id(label, "eq")
        return ""
    end):match("^%s*(.-)%s*$")
    if inner then content = "\\begin{" .. inner .. "}\n" .. content .. "\n\\end{" .. inner .. "}" end

    local inlines = pandoc.Inlines({pandoc.Math("DisplayMath", content)})
    if id then inlines:extend({pandoc.Space(), pandoc.Str("{#" .. id .. "}")}) end
    return inlines
end

local function is_latex(el)
    return el.format == "tex" or el.format == "latex"
end

-- Parses only LaTeX fragments identified by the Markdown reader.
local function read_latex(text)
    return pandoc.read(text, "latex+raw_tex", nil, {}):walk({
        Math = function(el)
            if el.mathtype == "DisplayMath" then return convert_equation(el.text) end
        end,
        RawInline = function(el)
            if is_latex(el) then return convert_reference(el) or convert_equation(el.text) end
        end,
        RawBlock = function(el)
            if not is_latex(el) then return end
            local math = convert_equation(el.text)
            if math then return pandoc.Para(math) end
        end
    })
end

function RawBlock(el)
    if is_latex(el) then return read_latex(el.text).blocks end
end

function RawInline(el)
    if not is_latex(el) then return end
    local blocks = read_latex(el.text).blocks
    if #blocks == 1 and (blocks[1].t == "Para" or blocks[1].t == "Plain") then
        return blocks[1].content
    end
end
