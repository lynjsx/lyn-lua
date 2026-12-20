-- Source Map v3 (Base64 VLQ) builder & lightweight JS minifier for compiled Lyn browser code.
--
-- Breakpoints in the .lynl file: lua_to_js starts each statement of a handler with a mark (its line) and ends the
-- function's body with an empty one. Pages of the dev server get the code with every mark as the start of a new line,
-- and an inline source map that says which line of the .lynl file it is (debug_js). So a statement of a handler is
-- never on a line with code that runs while the page loads, where a breakpoint would stop instead. All other output is
-- without the marks (strip). Strings in generated code are written as JSON, which escapes control characters, so a
-- mark can't be anything else.
local crypto = require("lyn.util.crypto")
local json = require("lyn.util.json")
local bit = require("bit")

local M = {}

local VLQ_CHARS = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"

function M.vlq_encode(value)
  local vlq = value < 0 and (bit.lshift(-value, 1) + 1) or bit.lshift(value, 1)
  local out = {}
  repeat
    local digit = bit.band(vlq, 31)
    vlq = bit.rshift(vlq, 5)
    if vlq > 0 then
      digit = bit.bor(digit, 32)
    end
    out[#out + 1] = VLQ_CHARS:sub(digit + 1, digit + 1)
  until vlq == 0
  return table.concat(out)
end

-- The start of the code of a line of the .lynl file, and the end of the code that belongs to one
function M.mark(line) return "\5" .. line .. "\6" end
M.END = "\5\6"

function M.strip(js) return (js:gsub("\5%d*\6", "")) end

function M.build_v3(source_path, source_content, mappings_list)
  -- mappings_list: array of { gen_line, gen_col, src_line, src_col } (1-based)
  local by_line = {}
  local max_line = 0
  for _, m in ipairs(mappings_list or {}) do
    local gl = m.gen_line or 1
    if gl > max_line then max_line = gl end
    by_line[gl] = by_line[gl] or {}
    by_line[gl][#by_line[gl] + 1] = m
  end

  local prev_src_line = 0
  local prev_src_col = 0
  local line_strs = {}
  for gl = 1, max_line do
    local segs = {}
    local prev_gen_col = 0
    local items = by_line[gl]
    if items then
      table.sort(items, function(a, b) return (a.gen_col or 0) < (b.gen_col or 0) end)
      for _, m in ipairs(items) do
        local gcol = math.max(0, (m.gen_col or 1) - 1)
        local sline = math.max(0, (m.src_line or 1) - 1)
        local scol = math.max(0, (m.src_col or 1) - 1)
        segs[#segs + 1] = M.vlq_encode(gcol - prev_gen_col)
          .. M.vlq_encode(0)
          .. M.vlq_encode(sline - prev_src_line)
          .. M.vlq_encode(scol - prev_src_col)
        prev_gen_col = gcol
        prev_src_line = sline
        prev_src_col = scol
      end
    end
    line_strs[gl] = table.concat(segs, ",")
  end

  local map = {
    version = 3,
    sources = json.array({ source_path or "component.lynl" }),
    sourcesContent = source_content and json.array({ source_content }) or nil,
    names = json.array({}),
    mappings = table.concat(line_strs, ";"),
  }
  return json.encode(map)
end

-- Marked code as a script of its own, named after the component, with its source map. source_path: the .lynl file's
-- path in the project; root: the project's folder. The map has the file's address and not its text, which would put
-- the code of server functions in the page.
function M.debug_js(marked, source_path, comp_name, root)
  local lines, mappings = {}, {}
  local from, src_line = 1, nil
  local function add(text)
    lines[#lines + 1] = text
    if src_line then mappings[#mappings + 1] = { gen_line = #lines, src_line = src_line } end
  end
  for s, line, e in marked:gmatch("()\5(%d*)\6()") do
    add(marked:sub(from, s - 1))
    from, src_line = e, tonumber(line)
  end
  add(marked:sub(from))
  local function address(path)
    return (path:gsub("[^%w%-%._~/]", function(c) return string.format("%%%02X", c:byte()) end))
  end
  local full = source_path:sub(1, 1) == "/" and source_path or (root .. "/" .. source_path)
  local map = M.build_v3("file://" .. address(full), nil, mappings)
  return table.concat(lines, "\n")
    .. "\n//# sourceURL=lyn:///" .. address((source_path:gsub("^/+", ""))) .. "." .. address(comp_name) .. ".js"
    .. "\n//# sourceMappingURL=data:application/json;charset=utf-8;base64," .. crypto.base64_encode(map) .. "\n"
end

-- Lightweight JS minifier preserving strings, regexes, word boundaries, ++/--, and decimal points
function M.minify_js(code)
  if type(code) ~= "string" or code == "" then return "" end
  local out = {}
  local i = 1
  local len = #code
  local prev = ""
  local function is_word(c)
    return c ~= "" and c:match("[A-Za-z0-9_%$]") ~= nil
  end
  while i <= len do
    local ch = code:sub(i, i)
    if ch == '"' or ch == "'" or ch == "`" then
      local start = i
      i = i + 1
      while i <= len do
        local c = code:sub(i, i)
        if c == "\\" then i = i + 2
        elseif c == ch then i = i + 1; break
        else i = i + 1 end
      end
      local tok = code:sub(start, i - 1)
      out[#out + 1] = tok
      prev = tok:sub(-1)
    elseif ch == "/" and code:sub(i + 1, i + 1) == "/" then
      local nl = code:find("\n", i + 2, true)
      i = nl and (nl + 1) or (len + 1)
    elseif ch == "/" and code:sub(i + 1, i + 1) == "*" then
      local close = code:find("*/", i + 2, true)
      i = close and (close + 2) or (len + 1)
    elseif ch == " " or ch == "\t" or ch == "\r" or ch == "\n" then
      local _, ws_end = code:find("^[ \t\r\n]+", i)
      i = ws_end + 1
      local nxt = code:sub(i, i)
      if nxt ~= "" then
        if (is_word(prev) and is_word(nxt))
          or (prev == "+" and nxt == "+")
          or (prev == "-" and nxt == "-")
          or (prev:match("[0-9]") and nxt == ".") then
          out[#out + 1] = " "
          prev = " "
        end
      end
    else
      out[#out + 1] = ch
      prev = ch
      i = i + 1
    end
  end
  return table.concat(out)
end

return M
