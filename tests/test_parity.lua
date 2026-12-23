-- Differential test: each fixture is Lua run by LuaJIT (the server side) and, compiled to JS by lua_to_js, by Node
-- on runtime/dist (the browser side, tests/js/parity-runner.js). Results are compared as a dump that shows each
-- key's type (1 vs "1", a list's keys 1..n), which JSON would hide.
--
-- Lua leaves pairs() order unspecified, so a map's order is compared where the server is deterministic: what
-- json_encode writes (lyn.util.json sorts the keys) and, for state the server sends (STATE below), the order
-- of its JSON, which the browser must keep. A few fixtures pin down what the browser does where JS can't be
-- Lua (BROWSER_ONLY); docs/browser-stdlib.md lists those differences.
--
-- LYN_PARITY_ROOT=<checkout> runs the fixtures through another checkout's compiler and runtime/dist (e.g. one of
-- origin/main, to see which cases catch its bugs): `LYN_PARITY_ROOT=../old luajit tests/run.lua test_parity`.
local T = require("harness")
local json = require("lyn.util.json")
local fs = require("lyn.util.fs")
local Helpers = require("lyn.runtime.helpers")

local root = os.getenv("LYN_PARITY_ROOT") or T.root
local LuaToJs = assert(loadfile(root .. "/lua/lyn/compiler/lua_to_js.lua"))()

-- Lua fixtures: function bodies, run as `(function() <body> end)()`
local FIXTURES = {
  -- Key order: JSON out sorts keys on the server; the browser must write the same text
  { "json mixed keys", 'return json_encode({ b = 1, [10] = 2, [2] = 3 })' },
  { "json integer-looking string keys", 'return json_encode({ ["10"] = "x", ["2"] = "y", z = 1 })' },
  { "json keys added after", 'local t = { a = 1 } t[5] = "e" t.b = 2 t[3] = "c" return json_encode(t)' },
  { "json keys deleted and re-added", 'local t = { a = 1, b = 2, [7] = 3 } t.a = nil t[7] = nil t.a = 4 t[7] = 5 return json_encode(t)' },
  { "keys deleted and re-added", 'local t = { a = 1, b = 2, [7] = 3 } t.a = nil t[7] = nil t.a = 4 return t' },
  { "json keys 1..n are a list", 'return json_encode({ [1] = "a", [2] = "b" })' },
  { "json keys 1..n given out of order", 'local t = {} t[2] = "b" t[1] = "a" return json_encode(t)' },
  { "json list with a hole", 'return json_encode({ 1, nil, 3 })' },
  { "json list with string keys", 'return json_encode({ "a", "b", x = 1 })' },
  { "json empty tables", 'return json_encode({ a = {}, b = { {} } })' },
  { "json numbers", 'return json_encode({ 0.1 + 0.2, 1 / 3, 1e15, 2 ^ 53, -0.5, 100 })' },
  { "json pretty", 'return json_encode({ b = { 1, 2 }, a = "x", [3] = true }, { pretty = true })' },
  { "json strings", 'return json_encode({ s = "a\\"b\\\\c\\n\\t\\1 é" })' },
  { "json_decode then encode keeps keys", [[return json_encode(json_decode('{"10":"a","2":"b","x":null,"y":[1,2]}'))]] },
  { "json_decode null is nil", [[local t = json_decode('{"a":null,"b":1}') return t.a == nil and t.b]] },
  { "json_decode invalid", [[return json_decode("nope") == nil]] },
  { "json_decode list", [=[return json_decode('[3,"x",[true]]')]=] },

  -- Loops
  { "pairs over a list", 'local out = {} for k, v in pairs({ "a", "b", "c" }) do out[#out + 1] = k .. "=" .. v end return table.concat(out, ",")' },
  { "ipairs stops at nil", 'local n = 0 for _, v in ipairs({ 1, 2, nil, 4 }) do n = n + v end return n' },
  { "ipairs over a table with keys", 'local out = "" for i, v in ipairs({ x = 9, "a", "b" }) do out = out .. i .. v end return out' },
  { "ipairs over keys given out of order", 'local t = {} t[2] = "b" t[1] = "a" t[3] = "c" local out = "" for i, v in ipairs(t) do out = out .. i .. v end return out' },
  { "pairs sum over mixed keys", 'local s = 0 for k, v in pairs({ a = 1, [5] = 2, 3 }) do s = s + v end return s' },
  { "pairs key types", 'local out = {} for k in pairs({ [10] = true, x = true, "y" }) do out[#out + 1] = type(k) end table.sort(out) return table.concat(out, ",")' },
  { "pairs skips removed keys", 'local t = { a = 1, b = 2 } t.a = nil local n = 0 for _ in pairs(t) do n = n + 1 end return n' },

  -- Length
  { "# of a string is bytes", 'return #"héllo"' },
  { "len of a string is bytes", 'return len("héllo")' },
  { "# of a map is 0", 'return #{ a = 1, b = 2 }' },
  { "len counts every key", 'return len({ a = 1, b = 2, 3 })' },
  { "# of a list", 'return #{ 1, 2, 3 }' },
  { "# after removing the last item", 'local t = { 1, 2, 3 } t[3] = nil return #t' },
  { "count of an empty table", 'return count({})' },

  -- Assignment
  { "string keys on an empty table", 'local t = {} t.name = "x" t.age = 3 return json_encode(t)' },
  { "a computed string key", 'local t = {} local k = "ab" t[k] = 1 return t' },
  { "an integer key on a map", 'local t = { a = 1 } t[5] = 2 return t' },
  { "nil in the middle of a list", 'local t = { 1, 2, 3 } t[2] = nil return json_encode(t)' },
  { "nested keys", 'local t = { x = { y = 1 } } t.x.y = 2 t.x.z = 3 t.x["w"] = { 1 } t.x.w[2] = 2 return t' },
  { "append with #t + 1", 'local t = {} for i = 1, 3 do t[#t + 1] = i * 10 end return t' },
  { "table.insert and table.remove", 'local t = {} table.insert(t, "a") table.insert(t, 1, "b") table.insert(t, "c") local r = table.remove(t, 1) return r .. ":" .. table.concat(t, ",")' },
  { "table.insert into keys 1..n", 'local t = { x = 1 } t[1] = "a" table.insert(t, "b") table.insert(t, 1, "z") return t' },
  { "table.concat numbers", 'return table.concat({ 1, 2.5, 0.1 + 0.2, 1e15 }, "|")' },
  { "table.sort", 'local t = { 3, 1, 2 } table.sort(t) local u = { "b", "a", "c" } table.sort(u, function(a, b) return a > b end) return table.concat(t) .. table.concat(u)' },

  -- Numbers and coercion
  { "string + number", 'return "10" + 1' },
  { "hex string + number", 'return "0x10" + 0' },
  { "number + string with spaces", 'return 1 + " 5 "' },
  { "negative modulo", 'return -7 % 3' },
  { "modulo by a negative", 'return 7 % -3' },
  { "float modulo", 'return 5.5 % 2' },
  { "division", 'return { 10 / 4, 10 / 2, 2 ^ 10, math.floor(-3.5), math.max(3, 7, 2) }' },
  { "tostring floats", 'return { tostring(0.1 + 0.2), tostring(1 / 3), tostring(1e15), tostring(1e100), tostring(2 ^ 53), tostring(1e-5) }' },
  { "tostring integers", 'return { tostring(10 / 2), tostring(-42), tostring(99999999999999), tostring(123456789012346) }' },
  { "tostring infinities", 'return { tostring(1 / 0), tostring(-1 / 0) }' },
  -- (not written -0.0: LuaJIT builds that keep whole numbers as integers, as Ubuntu's on ARM64, read that as 0)
  { "tostring -0", 'return tostring(-1 / math.huge)' },
  { "concat numbers", 'return 1 .. 2 .. "|" .. 0.1 + 0.2 .. "|" .. 1e15' },
  { "tonumber decimal", 'return { tonumber("  10  "), tonumber("1e2"), tonumber(".5"), tonumber("5."), tonumber("10abc"), tonumber(""), tonumber(true) }' },
  { "tonumber hex and binary", 'return { tonumber("0x1p4"), tonumber("-0x10"), tonumber("0x1.8"), tonumber("0b101") }' },
  { "tonumber with a base", 'return { tonumber("ff", 16), tonumber("fz", 16), tonumber("8", 8), tonumber("-ff", 16), tonumber("z", 36), tonumber(10, 16) }' },
  { "string.format", 'return string.format("%s|%5.1f|%d|%s|%s", 0.1 + 0.2, 3.14159, 42, true, nil)' },

  -- Truthiness
  { "0 and empty string are true", 'return (0 and "yes" or "no") .. ("" and "yes" or "no") .. (nil and "y" or "n") .. (false and "y" or "n")' },
  { "not", 'return { not 0, not nil, not "" }' },
  { "table_filter without a function", 'return table_filter({ 1, 0, false, "", 2 })' },

  -- Equality and comparison
  { "equality across types", 'return { 1 == "1", 1 == 1.0, "a" == "a", {} == {} }' },
  { "string comparison", 'return { "a" < "b", "10" < "9", "Z" < "a" }' },
  { "missing key is nil", 'local t = {} return t.missing == nil' },
  { "missing key on a map is nil", 'local t = { a = 1 } return { t["a"] ~= nil, t["b"] == nil, t.c == nil }' },

  -- Lyn helpers (lyn.runtime.helpers)
  { "table_keys of a list", 'local k = table_keys({ "x", "y" }) table.sort(k) return k' },
  { "table_values", 'local v = table_values({ a = 1, b = 2, 3 }) table.sort(v) return v' },
  { "table_reduce keys", 'return table_reduce({ 10, 20 }, function(acc, v, k) return acc + k end, 0)' },
  { "table_map over a map", 'return table_map({ a = 1, b = 2 }, function(v) return v end)' },
  { "table_map index", 'return table_map({ "a", "b" }, function(v, i) return v .. i end)' },
  { "table_merge lists", 'return table_merge({ 1, 2 }, { 3 })' },
  { "table_merge maps", 'return table_merge({ a = 1 }, { b = 2, a = 3 })' },
  { "table_merge list and map", 'return table_merge({ 1, 2 }, { x = 1 })' },
  { "table_slice", 'return { table_slice({ 1, 2, 3, 4 }, 2, 3), table_slice({ 1, 2, 3, 4 }, 2, -1), table_slice({ 1, 2, 3 }, 0) }' },
  { "table_reverse", 'return table_reverse({ 1, 2, 3 })' },
  { "table_sum", 'return table_sum({ 1, "2", x = 3 })' },
  { "table_contains and table_find", 'return { table_contains({ a = "x" }, "x"), table_find({ 5, 6, 7 }, function(v) return v > 5 end) }' },

  -- DC-04: strings are bytes in the browser too, as in LuaJIT (a cut character reads as U+FFFD on both sides)
  { "DC-04 string.sub on bytes", 'local s = "Héllo, Wörld! 👩‍👩‍👧" return { string.sub(s, 2, 5), string.sub(s, 2, 2), s:sub(1, 3), string.sub(s, -4), string.sub(s, 8, 8), #s, string.len(s), "x" }' },
  { "DC-04 string.upper and lower change ASCII letters only", 'return { string.upper("héllo wörld"), string.lower("ÉCOLE Ä"), ("abc"):upper(), strtoupper("ö"), strtolower("ÖA") }' },
  { "DC-04 string.find on bytes", 'local s = "Héllo, Wörld!" return { string.find(s, "W"), string.find(s, "ö", 1, true), string.find(s, "l+"), string.find(s, "x"), string.find(s, "o", -5), "x" }' },
  { "DC-04 string.byte, string.char, string.reverse", 'return { string.byte("é"), string.byte("é", 2), string.byte("abc", -1), string.char(72, 195, 169), string.reverse("abc"), string.reverse("é"), "x" }' },
  { "DC-04 patterns: match and captures", 'return { string.match("2026-12-17", "(%d+)-(%d+)"), string.match("key = value", "^(%w+)%s*=%s*(%w+)$"), string.match("  trim  ", "^%s*(.-)%s*$"), string.match("abc", "()b"), string.match("a.b", "%."), string.match("[x]", "%[(.)%]"), "x" }' },
  { "DC-04 patterns: gsub", 'return { (string.gsub("hello world", "o", "0")), (string.gsub("hello world", "(%w+)", "<%1>")), (string.gsub("abc", "%w", "%0%0")), (string.gsub("a,b,,c", ",+", ";")), (string.gsub("x = 1, y = 2", "(%w+) = (%w+)", "%2 = %1")), (string.gsub("abc", "", "-")), (string.gsub("hello", "l", { l = "L" })), (string.gsub("hello", "%a", function(c) return c:upper() end)), (string.gsub("abc", "b", "%%")), (string.gsub("aaa", "a", "b", 2)) }' },
  { "DC-04 patterns: frontier, balance, anchors, classes", 'return { string.find("THE (quick) fox", "%f[%a]%a+"), string.match("f(a(b)c)d", "%b()"), string.find("abc", "^b"), string.match("abc$", "c%$"), string.match("x9_Y", "[%w_]+"), string.match("tab\\there", "%s"), string.match("a-b", "[a%-]+"), string.match("ABCdef", "%u+"), string.match("hello", "l-o"), string.match("hello", "x?h"), "x" }' },
  { "DC-04 patterns on non-ASCII text", 'return { string.find("héllo", "l"), string.match("ñandú 42", "%d+"), (string.gsub("héllo", ".", "*")), string.match("Ünïcode", "[%a]+"), "x" }' },
  { "DC-04 gmatch", 'local out = {} for k, v in string.gmatch("a=1, b=2, c=3", "(%w+)=(%w+)") do out[#out + 1] = k .. v end for w in string.gmatch("one two", "%a+") do out[#out + 1] = w end return table.concat(out, ",")' },
  { "DC-04 string.format numbers", 'return string.format("%.2f|%.0f|%.0f|%5.1f|%-8.3f|%+d|%05d|%x|%X|%o|%e|%g|%g|%g|%d|%d|%.3d|%#x|% d", 0.126, 0.6, 2.4, 3.14159, -1/3, 5, 42, 255, 255, 8, 12345.678, 0.1, 1e20, 1/3, 3.7, -3.7, 7, 255, 4)' },
  { "DC-06 string.format %q and %s", [[return { string.format("%q", "a\"b\n0\0\1" .. "2\r"), string.format("[%5s|%-5s|%.2s|%s|%s]", "é", "ab", "héllo", 1 / 3, nil) }]] },
  { "DC-06 number_format", 'return { number_format(-0.5), number_format(0.125, 2), number_format(1e21), number_format(1250.5, 2), number_format(-0.004, 2), number_format(1234567.891, 2, ",", "."), number_format(0.5), number_format(1.005, 2), number_format(2.5), number_format("12.5", 1) }' },
  { "DC-03 round and math.round, math.clamp", 'return { round(1.005, 2), round(-2.5), round(2.5), math.round(1234.5678, -2), round(0.285, 2), round(1 / 3, 4), math.clamp(15, 0, 10), math.clamp(-1, 0, 10), math.round(-0.4) }' },
  { "DC-03 string helpers on bytes", 'return { strlen("héllo"), substr("héllo", 1, 2), substr("héllo", -3), substr("abc", 1), substr("abc", 5), substr("abcdef", 1, -2), ltrim("  a "), rtrim(" a  "), trim("\\t a \\n"), implode(",", { 1, "b", 2.5 }), implode({ "x", "y" }), explode(",", "a,,b") }' },
  { "DC-03 slugify, humanize, nl2br, htmlspecialchars", [[return { slugify("Hello Wörld!"), slugify("!!"), humanize("due_date"), humanize("firstName"), humanize("HELLO world"), nl2br("a\r\n\rb\n"), htmlspecialchars("<a href=\"x\">&'</a>") }]] },
  { "DC-03 table helpers", 'return { in_array(2, { 1, 2 }), table_unique({ 1, "1", 1, 2, "a", "a" }), array_sum({ 1, "2", 3.5 }), table_count({ a = 1, 2 }), abs(-3), floor(2.7), ceil("2.1"), min(3, 1, 2), max({ 4, 9, 1 }), time() > 0 }' },
  { "escapes in strings", [[return "\x41\u{41}\u{e9}\u{20AC}\u{1F600}a\z
    b\65\a\b\f\v"]] },
  { "long strings and comments", 'return [[\nfirst\nline]] .. [==[a]]b]==] --[==[ not ]] this ]==] .. "c" -- nor this\n .. "d"' },
  { "calls without parentheses", 'return { len"abc", table_count{ 1, 2 }, ("a-b"):upper() }' },
  { "math.pi and math.huge", 'return { math.pi, math.huge, -math.huge, 1e3, 0x1F }' },
  { "a local function that calls itself", 'local function f(n) if n == 0 then return 1 end return n * f(n - 1) end return f(5)' },
  { "a block of its own", 'local x = 1 do local x = 2 x = x + 1 end return x' },
  { "nested loops with a break and goto continue", 'local n = 0 for i = 1, 5 do if i == 2 then goto continue end for j = 1, 5 do if j > i then break end n = n + 1 end ::continue:: end return n' },
  { "while and repeat", 'local n = 0 while true do n = n + 1 if n > 5 then break end end repeat local done = n > 9 n = n + 1 until done return n' },
  { "steps down", 'local out = "" for i = 5, 1, -2 do out = out .. i end return out' },
  { "swapping", 'local a, b = 1, 2 a, b = b, a local t = { 1, 2 } t[1], t[2] = t[2], t[1] return { a, b, t }' },
  { "functions in tables", 'local t = { add = function(a, b) return a + b end } return t.add(1, 2)' },
  { "a function given a function", 'local function twice(f, x) return f(f(x)) end return twice(function(x) return x * 3 end, 2)' },
  { "powers go right, minus goes last", 'local n = 3 return { 2 ^ 3 ^ 2, -2 ^ 2, 2 ^ -1, -n ^ 2, 2 * -n ^ 2, not n ^ 2, 2 ^ -n ^ 2 }' },
  { "array_ names of the helpers", 'return { array_merge({ 1, 2 }, { 3 }), array_slice({ 1, 2, 3, 4 }, 1, 2), array_slice({ 1, 2, 3 }, -2), array_values({ 4, 5 }) }' },
  { "table_find by value, table_contains nothing", 'return { table_find({ 5, 6 }, 6), table_find({ 5 }, 7) == nil, table_contains({ 1 }, 2), len(nil), len(5) }' },
  { "DC-03 http_build_query", 'return http_build_query({ b = "x y", a = 1, c = true, d = false, e = "é&~" })' },
  { "DC-02 json numbers keep their value", 'return json_encode({ 2 ^ 53, 2 ^ 60, 1 / 3, 0.1, 1e21, 1e-7, 123456789.123, 9007199254740993, -1e300 })' },
  { "DC-13 json NaN and infinities are null", 'return json_encode({ a = 0 / 0, b = 1 / 0, c = -1 / 0, d = { 1 / 0 } })' },
}

-- State the server sends: t is built by `state` on the server, written into the page as JSON (lyn.util.json)
-- and read by the browser; body runs with it. The server half runs body with pairs() in its JSON's order.
local STATE = {
  { "state: mixed keys keep the server's order", "{ b = 1, [10] = 2, [2] = 3 }",
    'local out = "" for k, v in pairs(t) do out = out .. k .. "=" .. v .. "," end return out' },
  { "state: integer-looking string keys keep the server's order", '{ ["10"] = "x", ["9"] = "y", a = "z" }',
    'local out = "" for k, v in pairs(t) do out = out .. k .. "=" .. v .. "," end return out' },
  { "state: a list's keys are 1..n", '{ "a", "b" }',
    'local out = "" for k, v in pairs(t) do out = out .. k .. "=" .. v .. "," end return out' },
  { "state: nested map", '{ items = { [3] = "c", [1] = "a", [20] = "t" } }',
    'local out = "" for k, v in pairs(t.items) do out = out .. k .. "=" .. v .. "," end return out' },
  { "state: map values in order", '{ [100] = "x", [9] = "y", [10] = "z" }',
    'return table_values(t)' },
  { "state: json_encode", "{ b = 1, [10] = 2, [2] = 3, list = { 1, 2 } }", "return json_encode(t)" },
  { "state: read by key", "{ [10] = 'a', name = 'n' }", "return { t[10], t.name, t[2] }" },
}

-- What the browser does where JS can't be Lua: Lua's 1 and "1" are different keys, JS has one property "1"
-- (read back as the number 1); other non-string keys are their string.
local BROWSER_ONLY = {
  -- Written as in JS, which Lua itself doesn't take
  { "arrow functions", 'local twice = x => { return x * 2 } local add = (a, b) => { return a + b } local one = () => { return 1 } return { twice(4), add(1, 2), one() }', "{n1=n8,n2=n3,n3=n1}" },
  { "an arrow with one statement", 'local n = 0 local inc = by => n = n + by inc(2) inc(3) return n', "n5" },
  { "an arrow that does nothing", 'local f = () => {} return f() == nil', "true" },
  { "conditions as in JS", 'return { 1 > 0 ? "yes" : "no", nil ? 1 : ("ab"):upper(), nil || "x", 0 && "y", !nil }', '{n1=s"yes",n2=s"AB",n3=s"x",n4=s"y",n5=true}' },
  { "+= and -=", 'local n = 5 n += 2 n -= 4 return n', "n3" },
  { "1 and \"1\" are one key", 'return { [1] = "a", ["1"] = "b" }', '{n1=s"b"}' },
  { "json_decode's \"1\" key reads as 1", [[return json_decode('{"1":"a"}')]], '{n1=s"a"}' },
  { "a float key is its string", 'local t = {} t[1.5] = "x" return t', '{s"1.5"=s"x"}' },
  { "a boolean key is its string", 'local t = {} t[true] = 1 return t', '{s"true"=n1}' },
  { "maps built in the browser loop in insertion order", 'local t = { b = 1 } t[10] = 2 t[2] = 3 t.a = 4 t.b = nil t.b = 5 local out = "" for k in pairs(t) do out = out .. k .. "," end return out', 's"10,2,a,b,"' },
}

-- Each value with its type, a table's keys with theirs, sorted (pairs() order isn't Lua's to give)
local function num(v)
  if v ~= v then return "nan" end
  if v == math.huge then return "inf" elseif v == -math.huge then return "-inf" end
  if v == math.floor(v) and math.abs(v) < 2 ^ 53 then
    if v == 0 and 1 / v < 0 then return "-0" end
    return string.format("%d", v)
  end
  return string.format("%.17g", v)
end

local function dump(v)
  local tv = type(v)
  if v == nil or v == json.null then return "nil" end
  if tv == "boolean" then return tostring(v) end
  if tv == "number" then return "n" .. num(v) end
  if tv == "string" then return "s" .. json.encode(v) end
  if tv == "table" then
    local items = {}
    for k, x in pairs(v) do
      local tag = type(k) == "number" and ("n" .. num(k)) or type(k) == "string" and ("s" .. json.encode(k)) or ("b" .. tostring(k))
      items[#items + 1] = tag .. "=" .. dump(x)
    end
    table.sort(items)
    return "{" .. table.concat(items, ",") .. "}"
  end
  return tv
end

-- pairs() in the order lyn.util.json writes the keys (a list's 1..n, others sorted)
local function json_pairs(t)
  local keys = {}
  for k in pairs(t) do keys[#keys + 1] = k end
  table.sort(keys, function(a, b)
    if type(a) == "number" and type(b) == "number" then return a < b end
    return tostring(a) < tostring(b)
  end)
  local is_list = true
  for i, k in ipairs(keys) do if k ~= i then is_list = false end end
  if not is_list then
    table.sort(keys, function(a, b) return tostring(a) < tostring(b) end)
  end
  local i = 0
  return function()
    i = i + 1
    local k = keys[i]
    if k ~= nil then return k, t[k] end
  end
end

-- What a compiled .lynl file has in scope (FileCompiler's header): every helper browser code can call
local function server_env(state_pairs)
  local env = { math = Helpers.math }
  for name in pairs(LuaToJs.BUILTINS) do
    if Helpers[name] ~= nil and name ~= "type" and name ~= "tostring" and name ~= "tonumber" then env[name] = Helpers[name] end
  end
  if state_pairs then env.pairs = json_pairs end
  return setmetatable(env, { __index = _G })
end

local function run_server(body, t, state)
  local fn, err = loadstring("local t = ... return (function() " .. body .. " end)()", "=parity")
  assert(fn, err)
  setfenv(fn, server_env(state))
  local ok, res = pcall(fn, t)
  return ok and dump(res) or "error"
end

local function build(lua_expr)
  return setfenv(assert(loadstring("return " .. lua_expr)), {})()
end

local function compile(body, with_t)
  return (LuaToJs.transpile_expr("(function() " .. body .. " end)()", {
    path = "parity.lynl",
    locals = with_t and { t = true } or nil,
  }))
end

local function sh(s) return "'" .. s:gsub("'", "'\\''") .. "'" end

local node_ok = os.execute("node --version >/dev/null 2>&1")
if not (node_ok == 0 or node_ok == true) then
  io.stdout:write("  (skipped: no node on PATH)\n")
  return
end

-- Every case: { name, js, state (JSON), expect (dump), json (state written back) }
local cases = {}
local compile_errors = {}
local function add(name, body, expect, t, state_json)
  local ok, js = pcall(compile, body, t ~= nil)
  if not ok then
    compile_errors[name] = tostring(js)
    js = "(()=>{throw new Error('compile')})()"
  end
  cases[#cases + 1] = { name = name, js = js, state = state_json, expect = expect }
end

-- 123456789012345 is an exact tie at 14 digits. LuaJIT builds up to at least 2.1.1761786044 (Ubuntu's package) round
-- it up; later ones, like C and the browser, round it to even
if tostring(123456789012345) == "1.2345678901234e+14" then
  FIXTURES[#FIXTURES + 1] = { "tostring of a tie at 14 digits", 'return { tostring(123456789012345), tostring(123456789012355) }' }
end

-- 0.125, 0.5 and 2.5 are exact ties for %.2f and %.0f. The same LuaJIT builds round them away from zero; later ones,
-- like C and the browser, round them to even
if string.format("%.2f|%.0f|%.0f", 0.125, 0.5, 2.5) == "0.12|0|2" then
  FIXTURES[#FIXTURES + 1] = { "string.format of exact ties", 'return string.format("%.2f|%.0f|%.0f|%.1f", 0.125, 0.5, 2.5, 0.25)' }
end

for _, f in ipairs(FIXTURES) do
  add(f[1], f[2], run_server(f[2]))
end
for _, f in ipairs(STATE) do
  local t = build(f[2])
  local state_json = json.encode(t)
  add(f[1], f[3], run_server(f[3], t, true), t, state_json)
  cases[#cases].json = state_json
end
for _, f in ipairs(BROWSER_ONLY) do
  add("browser: " .. f[1], f[2], f[3])
end

local dir = fs.mkdtemp("lyn-parity")
local input = dir .. "/cases.json"
local payload = {}
for i, c in ipairs(cases) do payload[i] = { name = c.name, js = c.js, state = c.state or json.null } end
fs.write_file(input, json.encode(payload))
local p = io.popen("node " .. sh(T.root .. "/tests/js/parity-runner.js") .. " " .. sh(root .. "/runtime/dist") .. " " .. sh(input) .. " 2>&1")
local raw = p:read("*a")
p:close()
fs.rm_rf(dir)
local results = json.decode(raw)
assert(type(results) == "table", "parity-runner failed: " .. raw:sub(1, 2000))

local failed = {}
for i, c in ipairs(cases) do
  local r = results[i]
  T.test("parity: " .. c.name, function()
    if compile_errors[c.name] then error("does not compile: " .. compile_errors[c.name]) end
    if r.out ~= c.expect then
      error("server " .. c.expect .. "\n  browser " .. tostring(r.out) .. (r.err and (" (" .. r.err .. ")") or "") .. "\n  js: " .. c.js)
    end
  end)
  if c.json then
    -- what the browser sends back: the server's own text, keys in its order
    T.test("parity: " .. c.name .. " (state sent back)", function()
      if r.json ~= c.json then error("server " .. c.json .. "\n  browser " .. tostring(r.json)) end
    end)
  end
  if r.out ~= c.expect or (c.json and r.json ~= c.json) or compile_errors[c.name] then failed[#failed + 1] = c.name end
end
if os.getenv("LYN_PARITY_ROOT") then
  io.stdout:write(string.format("  parity against %s: %d of %d fixtures differ\n", root, #failed, #cases))
  for _, n in ipairs(failed) do io.stdout:write("    - " .. n .. "\n") end
end
