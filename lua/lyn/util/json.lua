-- Pure Lua RFC 8259 JSON encoder & decoder with null sentinel, array/object hints, and HTML-safe script encoding.
--
-- Limits (docs/endpoints.md, "JSON Input and Output"):
--   * decode refuses text nested deeper than MAX_DEPTH (128) arrays/objects, and text that isn't UTF-8; a lone
--     \uD800-\uDFFF escape (what JSON.stringify writes for a lone surrogate) reads as U+FFFD.
--   * encode writes numbers so they read back as the same double (shortest of %.15g/%.16g/%.17g, as JSON.stringify
--     does); NaN and +-inf as null (as JSON.stringify); invalid UTF-8 in a string as U+FFFD; and refuses values
--     nested deeper than MAX_ENCODE_DEPTH (256) and cycles, with an error.
local strutil = require("lyn.util.str")

local M = {}

M.MAX_DEPTH = 128
M.MAX_ENCODE_DEPTH = 256

local null_mt = {
  __tostring = function() return "null" end,
  __lyn_json_null = true,
}
M.null = setmetatable({}, null_mt)

local array_mt = { __lyn_json_type = "array" }
local object_mt = { __lyn_json_type = "object" }

function M.is_null(v)
  return v == M.null
end

function M.array(t)
  return setmetatable(t or {}, array_mt)
end

function M.object(t)
  return setmetatable(t or {}, object_mt)
end

-- Whether a table is a JSON list for sure: one that decode() read as a list, or that array() marked
function M.is_array(t)
  return type(t) == "table" and getmetatable(t) == array_mt
end

-- An object written with these keys in this order, such as a database row with its columns: a key without a value is
-- null, and values under other keys are left out.
function M.row(keys, values)
  return setmetatable(values or {}, { __lyn_json_type = "object", __lyn_json_keys = keys })
end

-- JSON text that decode() has accepted, as a value: encode() writes it as it is, without the white space between its
-- parts. For what must come out as it went in: a Lua number holds whole numbers up to 2^53 only, and an object has no
-- order.
local raw_mt = {}
function M.raw(text)
  local out, at = {}, 1
  while true do
    local open = text:find('"', at, true)
    out[#out + 1] = text:sub(at, (open or #text + 1) - 1):gsub("[ \t\r\n]+", "")
    if not open then break end
    local close = text:find('["\\]', open + 1)
    while text:byte(close) == 92 do close = text:find('["\\]', close + 2) end
    out[#out + 1] = text:sub(open, close)
    at = close + 1
  end
  return setmetatable({ text = table.concat(out) }, raw_mt)
end

local escape_map = {
  ['"'] = '\\"',
  ['\\'] = '\\\\',
  ['\b'] = '\\b',
  ['\f'] = '\\f',
  ['\n'] = '\\n',
  ['\r'] = '\\r',
  ['\t'] = '\\t',
}

local function for_tag(out)
  return (out:gsub("<", "\\u003c"):gsub(">", "\\u003e"):gsub("&", "\\u0026"):gsub("'", "\\u0027")
    :gsub("\226\128\168", "\\u2028"):gsub("\226\128\169", "\\u2029")) -- H-27: U+2028/U+2029
end

local function encode_string(s, hex_tag)
  local out = strutil.utf8_sanitize(s):gsub('[%z\1-\31\\"]', function(c)
    return escape_map[c] or string.format("\\u%04x", c:byte())
  end)
  return '"' .. (hex_tag and for_tag(out) or out) .. '"'
end

local function is_sequence(t)
  local mt = getmetatable(t)
  if mt == array_mt then return true end
  if mt == object_mt or (mt and mt.__lyn_json_keys) then return false end
  local max_i = 0
  local count = 0
  for k in pairs(t) do
    if type(k) ~= "number" or k < 1 or k % 1 ~= 0 then
      return false
    end
    if k > max_i then max_i = k end
    count = count + 1
  end
  if count == 0 then
    return true
  end
  return count == max_i
end

-- A number as JSON: integers below 2^53 as integers, others in the shortest form that reads back as the same
-- double (JSON.stringify keeps every digit too, so a value survives the trip to the browser and back)
local function encode_number(v)
  if v ~= v or v == math.huge or v == -math.huge then return "null" end
  if v == math.floor(v) and math.abs(v) < 9007199254740992 then
    return string.format("%.0f", v)
  end
  for p = 15, 16 do
    local s = string.format("%." .. p .. "g", v)
    if tonumber(s) == v then return s end
  end
  return string.format("%.17g", v)
end
M.encode_number = encode_number

local function encode_val(v, opts, depth, seen)
  if depth > M.MAX_ENCODE_DEPTH then
    error("JSON encoding exceeded maximum nesting depth (" .. M.MAX_ENCODE_DEPTH .. ")")
  end
  local tv = type(v)
  if v == nil or v == M.null then
    return "null"
  elseif tv == "boolean" then
    return v and "true" or "false"
  elseif tv == "number" then
    return encode_number(v)
  elseif tv == "string" then
    return encode_string(v, opts.hex_tag)
  elseif tv == "table" then
    if getmetatable(v) == raw_mt then return opts.hex_tag and for_tag(v.text) or v.text end
    if seen[v] then
      error("Circular reference detected during JSON encoding")
    end
    seen[v] = true
    local indent = opts.pretty and string.rep("  ", depth) or nil
    local next_indent = opts.pretty and string.rep("  ", depth + 1) or nil
    local res
    if is_sequence(v) then
      local parts = {}
      for i = 1, #v do
        parts[i] = encode_val(v[i], opts, depth + 1, seen)
      end
      if #parts == 0 then
        res = "[]"
      elseif opts.pretty then
        res = "[\n" .. next_indent .. table.concat(parts, ",\n" .. next_indent) .. "\n" .. indent .. "]"
      else
        res = "[" .. table.concat(parts, ",") .. "]"
      end
    elseif getmetatable(v) and getmetatable(v).__lyn_json_keys then
      local parts = {}
      for i, k in ipairs(getmetatable(v).__lyn_json_keys) do
        parts[i] = encode_string(k, opts.hex_tag) .. (opts.pretty and ": " or ":") .. encode_val(v[k], opts, depth + 1, seen)
      end
      if #parts == 0 then
        res = "{}"
      elseif opts.pretty then
        res = "{\n" .. next_indent .. table.concat(parts, ",\n" .. next_indent) .. "\n" .. indent .. "}"
      else
        res = "{" .. table.concat(parts, ",") .. "}"
      end
    else
      -- A JSON key is a string: 1 and "1" would be the same key. Each key is written once, the number's value
      -- winning (DC-26), as the browser reads "1" back as the number 1.
      local keys, vals, from_number = {}, {}, {}
      for k, val in pairs(v) do
        local ks = type(k) == "string" and k or tostring(k)
        if vals[ks] == nil then
          keys[#keys + 1] = ks
          vals[ks] = val
          from_number[ks] = type(k) == "number"
        elseif type(k) == "number" and not from_number[ks] then
          vals[ks] = val
          from_number[ks] = true
        end
      end
      if opts.sort_keys ~= false then
        table.sort(keys)
      end
      local parts = {}
      local sep = opts.pretty and ": " or ":"
      for i = 1, #keys do
        local ks = keys[i]
        local val = vals[ks]
        parts[i] = encode_string(ks, opts.hex_tag) .. sep .. encode_val(val, opts, depth + 1, seen)
      end
      if #parts == 0 then
        res = "{}"
      elseif opts.pretty then
        res = "{\n" .. next_indent .. table.concat(parts, ",\n" .. next_indent) .. "\n" .. indent .. "}"
      else
        res = "{" .. table.concat(parts, ",") .. "}"
      end
    end
    seen[v] = nil
    return res
  else
    error("Cannot encode Lua type '" .. tv .. "' to JSON")
  end
end

function M.encode(v, opts)
  return encode_val(v, opts or {}, 0, {})
end

-- UTF-8 code point encoder for \uXXXX escapes
local function codepoint_to_utf8(cp)
  if cp <= 0x7F then
    return string.char(cp)
  elseif cp <= 0x7FF then
    return string.char(0xC0 + math.floor(cp / 64), 0x80 + (cp % 64))
  elseif cp <= 0xFFFF then
    return string.char(
      0xE0 + math.floor(cp / 4096),
      0x80 + (math.floor(cp / 64) % 64),
      0x80 + (cp % 64)
    )
  else
    return string.char(
      0xF0 + math.floor(cp / 262144),
      0x80 + (math.floor(cp / 4096) % 64),
      0x80 + (math.floor(cp / 64) % 64),
      0x80 + (cp % 64)
    )
  end
end

local unescape_map = {
  ['"'] = '"',
  ['\\'] = '\\',
  ['/'] = '/',
  ['b'] = '\b',
  ['f'] = '\f',
  ['n'] = '\n',
  ['r'] = '\r',
  ['t'] = '\t',
}

function M.decode(str, opts)
  if type(str) ~= "string" then
    return nil, "Expected JSON string"
  end
  opts = opts or {}
  if not strutil.utf8_valid(str) then
    return nil, "JSON decode error: the text is not valid UTF-8"
  end
  local max_depth = opts.max_depth or M.MAX_DEPTH
  local use_null = opts.null_value
  local pos = 1
  local len = #str

  local function skip_ws()
    local _, e = str:find("^[ \t\r\n]+", pos)
    if e then pos = e + 1 end
  end

  local function fail(msg)
    error("JSON decode error at byte " .. pos .. ": " .. msg, 0)
  end

  local parse_value

  local function parse_string()
    pos = pos + 1 -- skip opening "
    local out = {}
    local start = pos
    while pos <= len do
      local b = str:byte(pos)
      if b == 34 then -- "
        if pos > start then out[#out + 1] = str:sub(start, pos - 1) end
        pos = pos + 1
        return table.concat(out)
      elseif b == 92 then -- \
        if pos > start then out[#out + 1] = str:sub(start, pos - 1) end
        pos = pos + 1
        if pos > len then fail("unterminated escape") end
        local esc = str:sub(pos, pos)
        if unescape_map[esc] then
          out[#out + 1] = unescape_map[esc]
          pos = pos + 1
        elseif esc == "u" then
          local hex = str:sub(pos + 1, pos + 4)
          if not hex:match("^[0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F]$") then
            fail("invalid \\u escape")
          end
          local cp = tonumber(hex, 16)
          pos = pos + 5
          -- A lone surrogate (JSON.stringify writes "\ud83d" for half an emoji) reads as U+FFFD (DC-05)
          if cp >= 0xD800 and cp <= 0xDBFF then
            local hex2 = str:sub(pos, pos + 1) == "\\u" and str:sub(pos + 2, pos + 5) or ""
            local cp2 = hex2:match("^%x%x%x%x$") and tonumber(hex2, 16) or nil
            if cp2 and cp2 >= 0xDC00 and cp2 <= 0xDFFF then
              cp = 0x10000 + (cp - 0xD800) * 0x400 + (cp2 - 0xDC00)
              pos = pos + 6
            else
              cp = 0xFFFD
            end
          elseif cp >= 0xDC00 and cp <= 0xDFFF then
            cp = 0xFFFD
          end
          out[#out + 1] = codepoint_to_utf8(cp)
        else
          fail("invalid escape '\\" .. esc .. "'")
        end
        start = pos
      elseif b < 32 then
        fail("unescaped control character in string")
      else
        pos = pos + 1
      end
    end
    fail("unterminated string")
  end

  local function parse_number()
    local s, e = str:find("^%-?%d+%.?%d*[eE]?[+-]?%d*", pos)
    if not s then fail("invalid number") end
    local raw = str:sub(s, e)
    if raw:match("^%-?0%d") or raw:match("%.$") or raw:match("[eE][+-]?$") then
      fail("malformed number '" .. raw .. "'")
    end
    local n = tonumber(raw)
    if not n then fail("invalid number '" .. raw:sub(1, 40) .. "'") end
    if n == math.huge or n == -math.huge then fail("number out of range") end
    pos = e + 1
    return n
  end

  local function parse_array(depth)
    pos = pos + 1 -- [
    local arr = {}
    skip_ws()
    if str:sub(pos, pos) == "]" then
      pos = pos + 1
      return setmetatable(arr, array_mt)
    end
    local idx = 1
    while true do
      skip_ws()
      arr[idx] = parse_value(depth + 1)
      idx = idx + 1
      skip_ws()
      local ch = str:sub(pos, pos)
      if ch == "]" then
        pos = pos + 1
        return setmetatable(arr, array_mt)
      elseif ch == "," then
        pos = pos + 1
      else
        fail("expected ',' or ']' in array")
      end
    end
  end

  local function parse_object(depth)
    pos = pos + 1 -- {
    local obj = {}
    skip_ws()
    if str:sub(pos, pos) == "}" then
      pos = pos + 1
      return setmetatable(obj, object_mt)
    end
    while true do
      skip_ws()
      if str:sub(pos, pos) ~= '"' then
        fail("expected string key in object")
      end
      local key = parse_string()
      skip_ws()
      if str:sub(pos, pos) ~= ":" then
        fail("expected ':' after object key")
      end
      pos = pos + 1
      skip_ws()
      obj[key] = parse_value(depth + 1)
      skip_ws()
      local ch = str:sub(pos, pos)
      if ch == "}" then
        pos = pos + 1
        return setmetatable(obj, object_mt)
      elseif ch == "," then
        pos = pos + 1
      else
        fail("expected ',' or '}' in object")
      end
    end
  end

  parse_value = function(depth)
    if depth > max_depth then fail("nested deeper than " .. max_depth .. " levels") end
    skip_ws()
    if pos > len then fail("unexpected end of JSON") end
    local ch = str:sub(pos, pos)
    if ch == '"' then
      return parse_string()
    elseif ch == "{" then
      return parse_object(depth)
    elseif ch == "[" then
      return parse_array(depth)
    elseif ch == "t" then
      if str:sub(pos, pos + 3) == "true" then pos = pos + 4; return true end
      fail("invalid literal")
    elseif ch == "f" then
      if str:sub(pos, pos + 4) == "false" then pos = pos + 5; return false end
      fail("invalid literal")
    elseif ch == "n" then
      if str:sub(pos, pos + 3) == "null" then pos = pos + 4; return use_null end
      fail("invalid literal")
    elseif ch == "-" or (ch >= "0" and ch <= "9") then
      return parse_number()
    else
      fail("unexpected character '" .. ch .. "'")
    end
  end

  local ok, result = pcall(function()
    local v = parse_value(0)
    skip_ws()
    if pos <= len then fail("trailing characters after JSON value") end
    return v
  end)
  if not ok then
    return nil, result
  end
  return result, nil
end

function M.decode_strict(str, opts)
  local val, err = M.decode(str, opts)
  if err then error(err, 2) end
  return val
end

function M.hex_tag(val)
  return M.encode(val, { hex_tag = true })
end

function M.pretty(val, indent)
  indent = indent or 0
  local pad = string.rep("  ", indent)
  local pad_in = string.rep("  ", indent + 1)
  if type(val) ~= "table" or M.is_null(val) then return M.encode(val) end
  local mt = getmetatable(val)
  local is_arr = (mt == array_mt) or (mt ~= object_mt and #val > 0 and next(val, #val) == nil)
  if is_arr then
    if #val == 0 then return "[]" end
    local parts = {}
    for i = 1, #val do parts[i] = pad_in .. M.pretty(val[i], indent + 1) end
    return "[\n" .. table.concat(parts, ",\n") .. "\n" .. pad .. "]"
  end
  local keys = {}
  for k in pairs(val) do keys[#keys + 1] = tostring(k) end
  if #keys == 0 then return "{}" end
  table.sort(keys)
  local parts = {}
  for _, k in ipairs(keys) do
    parts[#parts + 1] = pad_in .. M.encode(k) .. ": " .. M.pretty(val[k], indent + 1)
  end
  return "{\n" .. table.concat(parts, ",\n") .. "\n" .. pad .. "}"
end

return M
