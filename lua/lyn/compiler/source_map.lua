-- Source Map v3 (Base64 VLQ) builder & lightweight JS minifier for compiled Lyn browser code.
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
    sourcesContent = json.array({ source_content or "" }),
    names = json.array({}),
    mappings = table.concat(line_strs, ";"),
  }
  return json.encode(map)
end

function M.inline_debug_js(js_code, source_path, comp_name, source_content, mappings)
  local map_json = M.build_v3(source_path, source_content, mappings)
  local b64 = crypto.base64_encode(map_json)
  local safe_name = tostring(source_path or "component.lynl"):gsub("^/+", "")
  return js_code
    .. "\n//# sourceURL=lyn:///" .. safe_name .. "." .. tostring(comp_name or "App") .. ".js"
    .. "\n//# sourceMappingURL=data:application/json;charset=utf-8;base64," .. b64 .. "\n"
end

-- Whether a text has a source map in it, as inline_debug_js writes them
function M.has_map(text)
  return text:find("\n//# sourceMappingURL=data:application/json;charset=utf-8;base64,", 1, true) ~= nil
end

-- The text without those source maps, and without the file names before them
function M.without_maps(text)
  return (text:gsub("\n//# sourceURL=lyn:///[^\n]*\n//# sourceMappingURL=data:application/json;charset=utf%-8;base64,[%w+/=]*", ""))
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
