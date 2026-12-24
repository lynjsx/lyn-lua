-- String, HTML, URL, CSV, inflection, and table utilities shared across Lyn Lua.
local M = {}

-- Length of s without the trailing bytes that is_tail(byte) accepts. A backwards scan: gsub("%s+$", "") is quadratic
-- on a long run of spaces that is not at the end.
local function tail_len(s, is_tail)
  local n = #s
  while n > 0 and is_tail(s:byte(n)) do n = n - 1 end
  return n
end

local function is_space(b) return b == 32 or (b >= 9 and b <= 13) end

function M.trim(s)
  s = tostring(s or "")
  local first = s:find("%S")
  if not first then return "" end
  return s:sub(first, tail_len(s, is_space))
end

function M.ltrim(s)
  return (tostring(s or ""):gsub("^%s+", ""))
end

function M.rtrim(s)
  s = tostring(s or "")
  return s:sub(1, tail_len(s, is_space))
end

-- s without trailing occurrences of the one-byte string ch, in linear time.
function M.rtrim_char(s, ch)
  s = tostring(s or "")
  local c = ch:byte()
  return s:sub(1, tail_len(s, function(b) return b == c end))
end

-- A finite number from request input: a number, or a plain decimal string ("12", "-3.5", "1e3", spaces around).
-- nil for everything else tonumber() takes: "nan", "inf", "0x1F", "0b1", "1e999".
function M.decimal(v)
  local n
  if type(v) == "number" then
    n = v
  elseif type(v) == "string" and #v <= 400 then
    local s = M.trim(v)
    local mant, exp = s:match("^[+-]?([%d.]+)(.*)$")
    if not mant or not (mant:find("^%d+%.?%d*$") or mant:find("^%.%d+$")) then return nil end
    if exp ~= "" and not exp:find("^[eE][+-]?%d+$") then return nil end
    n = tonumber(s)
  end
  if n == nil or n ~= n or n == math.huge or n == -math.huge then return nil end
  return n
end

-- A whole number written as one ("42", "-7", " 3 ", "1e3"), within the range a double holds exactly (2^53);
-- "1.5", "abc", "1e400" and "" are nil
function M.integer(v)
  local n = M.decimal(v)
  if not n or n ~= math.floor(n) or math.abs(n) > 9007199254740991 then return nil end
  return n
end

function M.starts_with(s, prefix)
  s = tostring(s or "")
  prefix = tostring(prefix or "")
  return prefix == "" or s:sub(1, #prefix) == prefix
end

function M.ends_with(s, suffix)
  s = tostring(s or "")
  suffix = tostring(suffix or "")
  return suffix == "" or s:sub(-#suffix) == suffix
end

function M.contains(s, sub)
  s = tostring(s or "")
  sub = tostring(sub or "")
  return s:find(sub, 1, true) ~= nil
end

function M.split(s, sep, limit)
  s = tostring(s or "")
  if not sep or sep == "" then return { s } end
  local out = {}
  local start = 1
  local count = 0
  while true do
    if limit and count >= limit - 1 then
      out[#out + 1] = s:sub(start)
      break
    end
    local i, j = s:find(sep, start, true)
    if not i then
      out[#out + 1] = s:sub(start)
      break
    end
    out[#out + 1] = s:sub(start, i - 1)
    start = j + 1
    count = count + 1
  end
  return out
end

local HTML_ESC = {
  ["&"] = "&amp;",
  ["<"] = "&lt;",
  [">"] = "&gt;",
  ['"'] = "&quot;",
  ["'"] = "&#039;",
}

-- UTF-8: the length of the valid sequence starting at byte i of s (1-4), or 0 and the number of bytes that make up
-- its invalid start (the "maximal subpart" the WHATWG decoder replaces with one U+FFFD, as TextDecoder does)
local function utf8_seq(s, i, n)
  local c = s:byte(i)
  if c < 0x80 then return 1 end
  local len, lo, hi
  if c >= 0xC2 and c <= 0xDF then len, lo, hi = 2, 0x80, 0xBF
  elseif c == 0xE0 then len, lo, hi = 3, 0xA0, 0xBF
  elseif c == 0xED then len, lo, hi = 3, 0x80, 0x9F
  elseif c >= 0xE1 and c <= 0xEF then len, lo, hi = 3, 0x80, 0xBF
  elseif c == 0xF0 then len, lo, hi = 4, 0x90, 0xBF
  elseif c >= 0xF1 and c <= 0xF3 then len, lo, hi = 4, 0x80, 0xBF
  elseif c == 0xF4 then len, lo, hi = 4, 0x80, 0x8F
  else return 0, 1 end
  for k = 1, len - 1 do
    local b = i + k <= n and s:byte(i + k) or nil
    if not b or b < lo or b > hi then return 0, k end
    lo, hi = 0x80, 0xBF
  end
  return len
end

-- Whether s is valid UTF-8
function M.utf8_valid(s)
  if not s:find("[\128-\255]") then return true end
  local i, n = 1, #s
  while i <= n do
    local len = utf8_seq(s, i, n)
    if len == 0 then return false end
    i = i + len
  end
  return true
end

-- s with each invalid UTF-8 sequence replaced by U+FFFD, the way browsers decode bytes (TextDecoder)
function M.utf8_sanitize(s)
  if not s:find("[\128-\255]") then return s end
  local out, i, n, start = nil, 1, #s, 1
  while i <= n do
    local len, bad = utf8_seq(s, i, n)
    if len > 0 then
      i = i + len
    else
      out = out or {}
      out[#out + 1] = s:sub(start, i - 1)
      out[#out + 1] = "\239\191\189"
      i = i + bad
      start = i
    end
  end
  if not out then return s end
  out[#out + 1] = s:sub(start)
  return table.concat(out)
end

-- The number of characters (code points) in s; an invalid byte counts as one
function M.utf8_len(s)
  s = tostring(s or "")
  if not s:find("[\128-\255]") then return #s end
  local i, n, count = 1, #s, 0
  while i <= n do
    local len, bad = utf8_seq(s, i, n)
    i = i + (len > 0 and len or bad)
    count = count + 1
  end
  return count
end

-- Text for HTML (DC-27): invalid UTF-8 becomes U+FFFD, and so do the control characters HTML doesn't allow in a
-- document (all of C0 but tab, line feed, form feed and carriage return; and DEL)
local function html_text(s)
  if s:find("[%z\1-\8\11\14-\31\127]") then
    s = s:gsub("[%z\1-\8\11\14-\31\127]", "\239\191\189")
  end
  return M.utf8_sanitize(s)
end
M.html_text = html_text

function M.escape_html(s)
  return (html_text(tostring(s or "")):gsub("[&<>\"']", HTML_ESC))
end

local HTML_ENTITIES = {
  amp = "&", lt = "<", gt = ">", quot = '"', apos = "'",
  nbsp = "\194\160", copy = "\194\169", mdash = "\226\128\148", ndash = "\226\128\147",
  hellip = "\226\128\166", bull = "\226\128\162", middot = "\194\183",
  times = "\195\151", minus = "\226\136\146", rarr = "\226\134\146", larr = "\226\134\144",
}

local function utf8_char(cp)
  if cp > 0x10FFFF or (cp >= 0xD800 and cp <= 0xDFFF) then return "\239\191\189" end -- U+FFFD
  if cp <= 0x7F then return string.char(cp)
  elseif cp <= 0x7FF then return string.char(0xC0 + math.floor(cp / 64), 0x80 + (cp % 64))
  elseif cp <= 0xFFFF then
    return string.char(0xE0 + math.floor(cp / 4096), 0x80 + (math.floor(cp / 64) % 64), 0x80 + (cp % 64))
  else
    return string.char(0xF0 + math.floor(cp / 262144), 0x80 + (math.floor(cp / 4096) % 64), 0x80 + (math.floor(cp / 64) % 64), 0x80 + (cp % 64))
  end
end

-- Text for one log entry (H-40): request data in it can't start a new line, move the cursor or colour the terminal.
-- Line breaks become "\\n" (escaped), other control characters "\\xNN".
function M.log_safe(v, max)
  local s = tostring(v)
  if max and #s > max then s = s:sub(1, max) .. "..." end
  return (s:gsub("[%c\127]", function(c)
    if c == "\n" then return "\\n" elseif c == "\t" then return " " end
    return string.format("\\x%02x", c:byte())
  end):gsub("\194[\128-\159]", function(c) return string.format("\\x%02x", c:byte(2)) end))
end

function M.decode_html_entities(s)
  return (tostring(s or ""):gsub("&([^;&%s]+);", function(ent)
    if ent:sub(1, 2) == "#x" or ent:sub(1, 2) == "#X" then
      local cp = tonumber(ent:sub(3), 16)
      return cp and utf8_char(cp) or ("&" .. ent .. ";")
    elseif ent:sub(1, 1) == "#" then
      local cp = tonumber(ent:sub(2), 10)
      return cp and utf8_char(cp) or ("&" .. ent .. ";")
    end
    return HTML_ENTITIES[ent] or ("&" .. ent .. ";")
  end))
end

function M.raw_url_encode(s)
  return (tostring(s or ""):gsub("([^A-Za-z0-9_%-%.~])", function(c)
    return string.format("%%%02X", c:byte())
  end))
end

function M.url_encode(s)
  return (M.raw_url_encode(s):gsub("%%20", "+"):gsub("~", "%%7E"))
end

function M.url_decode(s)
  return (tostring(s or ""):gsub("%+", " "):gsub("%%([0-9a-fA-F][0-9a-fA-F])", function(h)
    return string.char(tonumber(h, 16))
  end))
end

-- What raw_url_encode() made of a text: "+" stays
function M.raw_url_decode(s)
  return (tostring(s or ""):gsub("%%(%x%x)", function(h) return string.char(tonumber(h, 16)) end))
end

-- A query string (or urlencoded body) as a table. A repeated key keeps its last value; keys ending in "[]" collect
-- their values, in order, in a list under the name without "[]" (tags[]=a&tags[]=b -> tags = { "a", "b" }), as
-- multipart forms do.
function M.parse_query(qs)
  local out = {}
  if type(qs) ~= "string" or qs == "" then return out end
  if qs:sub(1, 1) == "?" then qs = qs:sub(2) end
  local lists = {}
  for pair in qs:gmatch("[^&]+") do
    local k, v = pair:match("^([^=]*)=(.*)$")
    if not k then k, v = pair, "" end
    k, v = M.url_decode(k), M.url_decode(v)
    if #k > 2 and k:sub(-2) == "[]" then
      local name = k:sub(1, -3)
      local list = lists[name]
      if not list then
        -- "a" sent before "a[]": start the list with it
        list = { out[name] }
        lists[name] = list
        out[name] = list
      end
      list[#list + 1] = v
    else
      out[k] = v
      lists[k] = nil
    end
  end
  return out
end

function M.build_query(tbl)
  local keys = {}
  for k in pairs(tbl or {}) do keys[#keys + 1] = tostring(k) end
  table.sort(keys)
  local parts = {}
  for _, k in ipairs(keys) do
    local v = tbl[k]
    if v ~= nil then
      if type(v) == "boolean" then v = v and "1" or "0" end
      parts[#parts + 1] = M.url_encode(k) .. "=" .. M.url_encode(tostring(v))
    end
  end
  return table.concat(parts, "&")
end

function M.slugify(s)
  local slug = tostring(s or ""):lower():gsub("[^a-z0-9]+", "-"):gsub("^%-+", ""):gsub("%-+$", "")
  return slug ~= "" and slug or "general"
end

function M.humanize(s)
  local clean = tostring(s or ""):gsub("([a-z])([A-Z])", "%1 %2"):gsub("[_%-%.]+", " ")
  clean = M.trim(clean:gsub("%s+", " "))
  return (clean:lower():gsub("(%a)([%w]*)", function(a, b) return a:upper() .. b end))
end

function M.snake_case(s)
  local res = tostring(s or ""):gsub("([a-z0-9])([A-Z])", "%1_%2"):gsub("[%-%s]+", "_"):lower()
  return M.rtrim_char((res:gsub("^_+", "")), "_")
end

function M.pascal_case(s)
  local res = tostring(s or ""):gsub("[^A-Za-z0-9]+", " ")
  return (res:gsub("(%a)([%w]*)", function(a, b)
    -- "NoteCard" keeps its capitals; "NOTE" has none to keep
    return a:upper() .. (b:find("%l") and b or b:lower())
  end):gsub("%s+", ""))
end

function M.pluralize(word)
  local w = tostring(word or "")
  if w == "" then return w end
  if w:match("[^aeiou]y$") then
    return w:sub(1, -2) .. "ies"
  elseif w:match("[sx]$") or w:match("ch$") or w:match("sh$") then
    return w .. "es"
  elseif w:sub(-1) == "s" then
    return w
  end
  return w .. "s"
end

function M.levenshtein(a, b)
  a, b = tostring(a or ""), tostring(b or "")
  local la, lb = #a, #b
  if la == 0 then return lb end
  if lb == 0 then return la end
  local prev = {}
  for j = 0, lb do prev[j] = j end
  for i = 1, la do
    local curr = { [0] = i }
    local ca = a:byte(i)
    for j = 1, lb do
      local cost = (ca == b:byte(j)) and 0 or 1
      curr[j] = math.min(prev[j] + 1, curr[j - 1] + 1, prev[j - 1] + cost)
    end
    prev = curr
  end
  return prev[lb]
end

-- RFC-4180 CSV parser (handles BOM, quoted commas/newlines/escaped quotes)
M.CSV_MAX_ROWS = 100000
M.CSV_MAX_COLUMNS = 1000

-- opts.max_rows / opts.max_columns: raises above them (every row is mapped onto every header, so an unbounded header
-- line makes the cost rows x columns: 16 KB took seconds).
function M.csv_parse(text, opts)
  opts = opts or {}
  local max_rows = tonumber(opts.max_rows) or M.CSV_MAX_ROWS
  local max_columns = tonumber(opts.max_columns) or M.CSV_MAX_COLUMNS
  local function check(rows, row)
    if #rows > max_rows + 1 then error("CSV has too many rows (max " .. max_rows .. ")", 0) end
    if row then error("CSV has too many columns (max " .. max_columns .. ")", 0) end
  end
  local src = tostring(text or ""):gsub("^\239\187\191", "")
  local rows = {}
  local row = {}
  local cell = {}
  local in_quotes = false
  local i = 1
  local len = #src
  while i <= len do
    local ch = src:sub(i, i)
    if in_quotes then
      if ch == '"' and src:sub(i + 1, i + 1) == '"' then
        cell[#cell + 1] = '"'
        i = i + 2
      elseif ch == '"' then
        in_quotes = false
        i = i + 1
      else
        cell[#cell + 1] = ch
        i = i + 1
      end
    else
      if ch == '"' then
        in_quotes = true
        i = i + 1
      elseif ch == "," then
        row[#row + 1] = table.concat(cell)
        cell = {}
        if #row >= max_columns then check(rows, true) end
        i = i + 1
      elseif ch == "\r" and src:sub(i + 1, i + 1) == "\n" then
        row[#row + 1] = table.concat(cell)
        rows[#rows + 1] = row
        check(rows)
        row = {}; cell = {}
        i = i + 2
      elseif ch == "\n" or ch == "\r" then
        row[#row + 1] = table.concat(cell)
        rows[#rows + 1] = row
        check(rows)
        row = {}; cell = {}
        i = i + 1
      else
        cell[#cell + 1] = ch
        i = i + 1
      end
    end
  end
  if #cell > 0 or #row > 0 then
    row[#row + 1] = table.concat(cell)
    local non_empty = false
    for _, c in ipairs(row) do
      if M.trim(c) ~= "" then non_empty = true; break end
    end
    if non_empty then rows[#rows + 1] = row end
  end
  if #rows == 0 then return {}, {} end
  local headers = {}
  for idx, h in ipairs(rows[1]) do
    headers[idx] = M.trim(h):lower()
  end
  local objects = {}
  for r = 2, #rows do
    local line = rows[r]
    local obj = {}
    local any = false
    for idx, h in ipairs(headers) do
      if h ~= "" then
        local v = M.trim(line[idx] or "")
        if v ~= "" then any = true end
        obj[h] = v
      end
    end
    if any then objects[#objects + 1] = obj end
  end
  return objects, headers
end

-- Cells that a spreadsheet would run as a formula (=, +, -, @, tab, CR, LF first) get a leading apostrophe (H-44).
-- Plain numbers, negative ones included, are left as they are.
function M.csv_cell(v)
  local s = tostring(v == nil and "" or v)
  if type(v) == "string" and s:find("^[=+@\t\r\n-]") and not s:match("^[+-]?%d+%.?%d*$")
    and not s:match("^[+-]?%d+%.?%d*[eE][+-]?%d+$") then
    s = "'" .. s
  end
  return s
end

function M.csv_encode(headers, rows)
  local function esc(v)
    return '"' .. M.csv_cell(v):gsub('"', '""') .. '"'
  end
  local lines = {}
  local hcells = {}
  for i, h in ipairs(headers) do hcells[i] = esc(h) end
  lines[1] = table.concat(hcells, ",")
  for _, row in ipairs(rows) do
    local cells = {}
    for i, h in ipairs(headers) do
      cells[i] = esc(row[h])
    end
    lines[#lines + 1] = table.concat(cells, ",")
  end
  return table.concat(lines, "\n") .. "\n"
end

function M.deep_copy(v, seen)
  if type(v) ~= "table" then return v end
  seen = seen or {}
  if seen[v] then return seen[v] end
  local out = {}
  seen[v] = out
  for k, val in pairs(v) do
    out[M.deep_copy(k, seen)] = M.deep_copy(val, seen)
  end
  return setmetatable(out, getmetatable(v))
end

function M.is_list(t)
  if type(t) ~= "table" then return false end
  local n = 0
  for k in pairs(t) do
    if type(k) ~= "number" or k < 1 or k % 1 ~= 0 then return false end
    if k > n then n = k end
  end
  local count = 0
  for _ in pairs(t) do count = count + 1 end
  return count == n
end

function M.keys(t)
  local out = {}
  for k in pairs(t or {}) do out[#out + 1] = k end
  return out
end

function M.merge(a, b)
  local out = {}
  for k, v in pairs(a or {}) do out[k] = v end
  for k, v in pairs(b or {}) do out[k] = v end
  return out
end

function M.map(list, fn)
  local out = {}
  for i, v in ipairs(list or {}) do out[i] = fn(v, i) end
  return out
end

-- `s` as a Lua pattern that matches exactly `s`
function M.lua_pattern(s)
  return (s:gsub("%%", "%%%%"):gsub("[%^%$%(%)%.%[%]%*%+%-%?]", "%%%0"):gsub("%z", "%%z"))
end

-- s with every `find` in it, taken as it is, replaced by `by`
function M.replace_all(s, find, by)
  if find == "" or not s:find(find, 1, true) then return s end
  return table.concat(M.split(s, find), by)
end

function M.contains_value(list, value)
  for _, v in ipairs(list or {}) do
    if v == value then return true end
  end
  return false
end

return M
