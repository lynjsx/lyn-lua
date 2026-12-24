-- What Lua itself says about a .lynl page, for the language server: the compiled Lua is loaded (never run), so a
-- syntax error is reported as Lua words it, at its line (each line of the compiled Lua is the same line of the
-- .lynl file, FileCompiler). Then LuaJIT's bytecode of that chunk is read for the globals it reads: a name that is
-- no local, no standard Lua global, no Lyn helper and nothing the project defines is a read of a global nobody
-- defines (a typo, or a local that went out of scope), which Lua would only find at run time as nil.
local str = require("lyn.util.str")
local fs = require("lyn.util.fs")
local JsxParser = require("lyn.compiler.jsx_parser")
local SourceFile = require("lyn.compiler.source_file")

local M = {}

-- Lua 5.1 / LuaJIT globals (and the few of 5.2+ that LuaJIT provides), plus OpenResty's `ngx`
local STANDARD = {}
for name in ([[_G _VERSION _ENV arg assert bit collectgarbage coroutine debug dofile error gcinfo getfenv getmetatable io
  ipairs jit load loadfile loadstring math module newproxy next os package pairs pcall print rawequal rawget rawlen
  rawset require select setfenv setmetatable string table tonumber tostring type unpack utf8 xpcall ffi ngx]]):gmatch("%S+") do
  STANDARD[name] = true
end
M.STANDARD = STANDARD

local lyn_names
-- Every name Lyn gives a page: the server helpers, the names the browser compiler knows, the modules a bootstrap
-- script sees, and the documented page helpers
local function lyn_helpers()
  if lyn_names then return lyn_names end
  lyn_names = {}
  local function add_keys(t) for k in pairs(t or {}) do if type(k) == "string" then lyn_names[k] = true end end end
  local ok, Helpers = pcall(require, "lyn.runtime.helpers")
  if ok then add_keys(Helpers) end
  local ok2, LuaToJs = pcall(require, "lyn.compiler.lua_to_js")
  if ok2 then add_keys(LuaToJs.BUILTINS) end
  for name in ([[state context live call navigate is_allowed isAllowed z_index z_index_next db validate dispatch
    props children Lyn Db Schema Model Auth Session Live Queue Mailer Storage Schedule Admin Permissions Attributes
    Mesh Cache Context RpcError Response UploadedFile Page]]):gmatch("%S+") do
    lyn_names[name] = true
  end
  return lyn_names
end

-- The browser's globals a handler can use (window, document, console...)
local browser_names
local function lua_to_js_globals()
  if not browser_names then
    local ok, LuaToJs = pcall(require, "lyn.compiler.lua_to_js")
    browser_names = ok and LuaToJs.BROWSER_GLOBALS or {}
  end
  return browser_names
end

-- LuaJIT's bytecode reader: nil (and a note on stderr, once) where Lua isn't LuaJIT
local jutil, bcnames, warned
local function bytecode_tools()
  if bcnames then return jutil, bcnames end
  local ok, ju = pcall(require, "jit.util")
  local ok2, vmdef = pcall(require, "jit.vmdef")
  if not (ok and ok2 and ju and vmdef and vmdef.bcnames) then
    if not warned then
      warned = true
      io.stderr:write("lynlua lsp: LuaJIT's jit.util/jit.vmdef are not available: undefined names are not checked\n")
    end
    return nil
  end
  jutil, bcnames = ju, vmdef.bcnames
  return jutil, bcnames
end

-- { {op = "GGET"|"GSET", name =, line =}, ... } for a loaded chunk and every function inside it
function M.global_accesses(chunk)
  local ju, names = bytecode_tools()
  if not ju then return nil end
  local out = {}
  local function walk(fn)
    local fi = ju.funcinfo(fn)
    if fi.children then
      for n = -1, -1000000000, -1 do
        local k = ju.funck(fn, n)
        if k == nil then break end
        if type(k) == "proto" then walk(k) end
      end
    end
    for pc = 1, 1000000000 do
      local ins = ju.funcbc(fn, pc)
      if not ins then break end
      local op = names:sub(6 * (ins % 256) + 1, 6 * (ins % 256) + 6):gsub("%s+$", "")
      if op == "GGET" or op == "GSET" then
        local d = math.floor(ins / 65536)
        local name = ju.funck(fn, -d - 1)
        if type(name) == "string" then
          out[#out + 1] = { op = op, name = name, line = ju.funcinfo(fn, pc).currentline or 0 }
        end
      end
    end
  end
  walk(chunk)
  return out
end

-- The globals a piece of Lua sets (nil when it doesn't load)
local function globals_set_by(code, chunkname)
  local chunk = load(code, chunkname, "t")
  if not chunk then return nil end
  local acc = M.global_accesses(chunk)
  if not acc then return nil end
  local set = {}
  for _, a in ipairs(acc) do if a.op == "GSET" then set[a.name] = true end end
  return set
end

-- The globals a .lynl file defines, read from its text: its `function name(...)` (what the app puts in _G when the
-- file loads, Project:load_compiled) and assignments to names at the start of a line
local function globals_of_lynl(text)
  local set = {}
  for line in (text .. "\n"):gmatch("([^\n]*)\n") do
    local name = line:match("^%s*function%s+([%a_][%w_]*)")
    if name then set[name] = true end
    local g = line:match("^([%a_][%w_]*)%s*=[^=]")
    if g and g ~= "local" then set[g] = true end
    local multi = line:match("^([%a_][%w_]*%s*,[%w_%s,]*)=[^=]")
    if multi then for n in multi:gmatch("[%a_][%w_]*") do set[n] = true end end
  end
  return set
end

-- The folder of a project: the nearest one up from the file with a lyn.json, an app/boot.lua or, as before, a
-- bootstrap.lua
function M.project_root(file)
  if not file or file == "" then return nil end
  local dir = fs.dirname(file)
  for _ = 1, 32 do
    for _, name in ipairs({ "lyn.json", "app/boot.lua", "bootstrap.lua" }) do
      if fs.is_file(fs.join(dir, name)) then return dir end
    end
    local parent = fs.dirname(dir)
    if not parent or parent == dir or parent == "" then break end
    dir = parent
  end
  return nil
end

-- The globals the text of a project's file defines
local function globals_of_text(abs, text)
  if SourceFile.is(abs) then return globals_of_lynl(text) end
  -- A Lua file: what its bytecode sets, or (when it doesn't load) what its text looks like it defines
  return globals_set_by(text, "=" .. abs) or globals_of_lynl(text)
end

-- What each file of a project defines, kept while its mtime and size stay the same
local file_cache = {}
local function file_globals(abs)
  local st = fs.stat(abs)
  if not st then return {} end
  local sig = tostring(st.mtime) .. ":" .. tostring(st.size)
  local c = file_cache[abs]
  if c and c.sig == sig then return c.set end
  local set = globals_of_text(abs, fs.read_file(abs) or "")
  file_cache[abs] = { sig = sig, set = set }
  return set
end

-- Every global the project's other files define (the .lynl pages and components, app/boot.lua and its Lua
-- modules): those are in _G when the page runs. `open` (uri -> text, the files open in the editor) wins over the disk:
-- a function just written in another tab counts before it is saved, as does a file not saved yet.
function M.project_globals(file, open)
  local root = M.project_root(file)
  local set = {}
  local edited = {}
  for uri, text in pairs(open or {}) do
    local path = M.uri_path(uri)
    if path and path ~= file and type(text) == "string" then edited[path] = text end
  end
  local function add(abs)
    if abs == file then return end
    local text = edited[abs]
    edited[abs] = nil
    for k in pairs(text and globals_of_text(abs, text) or file_globals(abs)) do set[k] = true end
  end
  local in_project
  if not root then
    -- A file of its own: the other .lynl files next to it are the app
    root = file and fs.dirname(file) or nil
    if not root then return set end
    for _, name in ipairs(fs.is_dir(root) and fs.list_dir(root) or {}) do
      if SourceFile.is(name) then add(fs.join(root, name)) end
    end
    in_project = function(path) return fs.dirname(path) == root and SourceFile.is(path) end
  else
    for _, abs in ipairs(fs.walk(root, { extensions = str.merge({ lua = true }, SourceFile.SET), max_files = 3000 })) do add(abs) end
    in_project = function(path)
      return path:sub(1, #root + 1) == root .. "/" and (SourceFile.is(path) or path:sub(-4) == ".lua")
    end
  end
  -- (open files that aren't on disk yet)
  for path in pairs(edited) do
    if in_project(path) then add(path) end
  end
  return set
end

-- Where a Lua error message ("chunk:12: msg") points, in a file of `nlines` lines: an error after the last line
-- (a missing `end` found in the code Lyn adds after the page) goes on the line Lua names as the opener, or the last
local function syntax_diagnostic(err, nlines, lines)
  local msg = tostring(err)
  local line, rest = msg:match("^[^\n]-:(%d+):%s*(.*)$")
  line = tonumber(line) or 1
  rest = rest or msg
  if line > nlines then
    local opener = tonumber(rest:match("at line (%d+)%)"))
    line = (opener and opener <= nlines) and opener or nlines
  end
  local text = lines[line] or ""
  local near = rest:match("near '([^']+)'")
  local col = 0
  if near then
    local at = text:find(near, 1, true)
    if at then col = at - 1 end
    -- The token Lua stopped at starts its line and the code before it ends in an operator (`x = a +` then a new
    -- statement): the line with the operator is the one to fix
    if at and text:sub(1, at - 1):match("^%s*$") then
      local prev = line - 1
      while prev >= 1 and (lines[prev]:match("^%s*$") or lines[prev]:match("^%s*%-%-")) do prev = prev - 1 end
      local code = prev >= 1 and (lines[prev]:gsub("%s*%-%-.*$", ""):gsub("%s+$", "")) or ""
      local op = code:match("(%.%.)$") or code:match("([=~<>]=)$") or code:match("([%+%-%*/%%%^<>=,])$")
        or code:match("[^%w_](and)$") or code:match("[^%w_](or)$") or code:match("[^%w_](not)$")
      if op then
        return {
          range = { start = { line = prev - 1, character = #code - #op }, ["end"] = { line = prev - 1, character = #code } },
          severity = 1,
          source = "lua",
          message = "'" .. op .. "' at the end of this line has nothing after it (Lua: " .. rest .. " on line " .. line .. ")",
        }
      end
    end
  end
  return {
    range = { start = { line = line - 1, character = col }, ["end"] = { line = line - 1, character = math.max(#text, col + 1) } },
    severity = 1,
    source = "lua",
    message = rest,
  }
end

-- The column (0-based) of `name` on a line of source as a read of a variable: a whole word, not after `.` or `:`,
-- not in a string or a comment; nil when the line has none (the read is in code Lyn wrote, not the page)
local function column_of(line, name)
  local i, n = 1, #line
  local quote = nil
  while i <= n do
    local c = line:sub(i, i)
    if quote then
      if c == "\\" then i = i + 1 elseif c == quote then quote = nil end
      i = i + 1
    elseif c == '"' or c == "'" then
      quote = c
      i = i + 1
    elseif c == "-" and line:sub(i, i + 1) == "--" then
      return nil
    elseif c:match("[%a_]") then
      local j = i
      while j <= n and line:sub(j, j):match("[%w_]") do j = j + 1 end
      local word = line:sub(i, j - 1)
      if word == name then
        local head = line:sub(1, i - 1):gsub("%s+$", "")
        local field = (head:sub(-1) == "." and head:sub(-2) ~= "..") or (head:sub(-1) == ":" and head:sub(-2) ~= "::")
        if not field then return i - 1 end
      end
      i = j
    else
      i = i + 1
    end
  end
  return nil
end

-- The page as plain Lua for the scope check, line for line: each JSX element becomes a call with the Lua of its
-- attributes and children as arguments, so a handler is a function in the scope it was written in, the way the
-- compiler sees it (the compiled Lua leaves out what only runs in the browser). nil when that isn't Lua (a
-- handler written as an arrow function) or the lines wouldn't match.
function M.shadow_lua(text, path)
  local ok, template, nodes = pcall(JsxParser.extract, text, path or "page.lynl")
  if not ok then return nil end
  local line_at = {}
  do
    local line = 1
    for i = 1, #text do
      line_at[i] = line
      if text:byte(i) == 10 then line = line + 1 end
    end
    line_at[#text + 1] = line
  end
  local function line_of(off) return line_at[math.max(1, math.min(off or 1, #text + 1))] end
  local function newlines(s) local _, k = s:gsub("\n", "") return k end

  local expand_code
  local function expand_node(node)
    local items = {}
    for _, a in ipairs(node.attrs or {}) do
      if a.kind == "expr" and a.expr and a.expr.kind == "expr" then items[#items + 1] = { off = a.expr.offset, expr = a.expr } end
    end
    for _, c in ipairs(node.children or {}) do
      if c.kind == "expr" then items[#items + 1] = { off = c.offset, expr = c }
      elseif c.kind == "element" then items[#items + 1] = { off = c.start_offset, node = c } end
    end
    table.sort(items, function(x, y) return x.off < y.off end)
    local out = { "__lyn_jsx(" }
    local cur = line_of(node.start_offset)
    for _, it in ipairs(items) do
      local target = line_of(it.off)
      if target > cur then out[#out + 1] = string.rep("\n", target - cur); cur = target end
      local piece = it.node and expand_node(it.node) or ("(" .. expand_code(it.expr.raw_code or it.expr.code or "nil") .. ")")
      out[#out + 1] = piece .. ", "
      cur = cur + newlines(piece)
    end
    out[#out + 1] = "nil)"
    local last = line_of(node.end_offset)
    if last > cur then out[#out + 1] = string.rep("\n", last - cur) end
    return table.concat(out)
  end
  expand_code = function(code)
    return (code:gsub("__LYN_JSX_(%d+)__(\n*)", function(id, nls)
      local node = nodes[tonumber(id)]
      if not node then return nil end
      local k = newlines(text:sub(node.start_offset, node.end_offset))
      return expand_node(node) .. nls:sub(k + 1)
    end))
  end
  local shadow = expand_code(template)
  if newlines(shadow) ~= newlines(template) then return nil end
  return shadow
end

-- The column of byte `col` (0-based) of `line` as LSP counts it: in UTF-16 units, so a 2- or 3-byte UTF-8 character
-- is one and a 4-byte one (an emoji) two
local function utf16(line, col)
  local units = 0
  for i = 1, math.min(col, #line) do
    local b = line:byte(i)
    if b < 0x80 or b >= 0xC0 then units = units + (b >= 0xF0 and 2 or 1) end
  end
  return units + math.max(0, col - #line)
end
M.utf16 = utf16

local function in_utf16(diags, lines)
  for _, d in ipairs(diags) do
    local line = lines[d.range.start.line + 1] or ""
    d.range.start.character = utf16(line, d.range.start.character)
    d.range["end"].character = utf16(line, d.range["end"].character)
  end
  return diags
end

-- Diagnostics for a page that compiled: `lua_code` is the compiled Lua, `text` the page, `file` its path (or nil),
-- `open` the files open in the editor (uri -> text)
function M.diagnostics(text, lua_code, file, open)
  local lines = str.split(text or "", "\n")
  local nlines = math.max(1, #lines)
  local chunk, err = load(lua_code, "=" .. (file or "page.lynl"), "t")
  if not chunk then return in_utf16({ syntax_diagnostic(err, nlines, lines) }, lines) end

  -- The scope check reads the page as Lua (handlers included), or the compiled Lua when that can't be had
  local shadow = M.shadow_lua(text, file)
  local schunk = shadow and load(shadow, "=" .. (file or "page.lynl"), "t")
  local acc = M.global_accesses(schunk or chunk)
  if not acc then return {} end
  local browser = schunk and lua_to_js_globals() or {}
  local defined = {}
  for _, a in ipairs(acc) do if a.op == "GSET" then defined[a.name] = true end end
  local helpers = lyn_helpers()
  local project
  local out, seen = {}, {}
  for _, a in ipairs(acc) do
    if a.op == "GGET" and not defined[a.name] and not STANDARD[a.name] and not helpers[a.name] and not browser[a.name]
      and a.name:sub(1, 2) ~= "__"
      and a.line >= 1 and a.line <= #lines then
      project = project or M.project_globals(file, open)
      if not project[a.name] then
        local col = column_of(lines[a.line], a.name)
        local key = a.line .. ":" .. a.name
        if col and not seen[key] then
          seen[key] = true
          out[#out + 1] = {
            range = { start = { line = a.line - 1, character = col }, ["end"] = { line = a.line - 1, character = col + #a.name } },
            severity = 1,
            source = "lua",
            message = "accessing undefined variable '" .. a.name .. "' (no local, Lua global, Lyn helper or function "
              .. "of this app has this name)",
          }
        end
      end
    end
  end
  table.sort(out, function(x, y)
    if x.range.start.line ~= y.range.start.line then return x.range.start.line < y.range.start.line end
    return x.range.start.character < y.range.start.character
  end)
  return in_utf16(out, lines)
end

-- The path of a file:// URI (nil for other URIs)
function M.uri_path(uri)
  if type(uri) ~= "string" then return nil end
  local p = uri:match("^file://(.*)$")
  if not p then
    if uri:sub(1, 1) == "/" then return uri end
    return nil
  end
  p = p:gsub("%%(%x%x)", function(h) return string.char(tonumber(h, 16)) end)
  if p:match("^/%a:/") then p = p:sub(2) end
  return p
end

return M
