-- Lua expression & statement transpiler to browser JavaScript for reactive .lynl components.
local CompileError = require("lyn.compiler.compile_error")
local json = require("lyn.util.json")
local str = require("lyn.util.str")

local M = {}

-- Lua/Lyn builtins compiled to __pe.php.<name>
M.BUILTINS = {
  -- core
  len = "len", tostring = "tostring", tonumber = "tonumber", type = "type_of",
  -- string helpers
  strlen = "strlen", strtolower = "strtolower", strtoupper = "strtoupper",
  trim = "trim", ltrim = "ltrim", rtrim = "rtrim",
  str_contains = "str_contains", str_starts_with = "str_starts_with", str_ends_with = "str_ends_with",
  str_replace = "str_replace", substr = "substr", split = "split",
  explode = "explode", implode = "implode", sprintf = "sprintf",
  urlencode = "urlencode", rawurlencode = "rawurlencode", http_build_query = "http_build_query",
  escape_html = "escape_html", htmlspecialchars = "htmlspecialchars", nl2br = "nl2br",
  slugify = "slugify", humanize = "humanize", number_format = "number_format",
  -- table / array helpers
  count = "count", array_map = "array_map", array_filter = "array_filter",
  array_values = "array_values", array_keys = "array_keys", array_merge = "array_merge",
  array_slice = "array_slice", array_sum = "array_sum", in_array = "in_array",
  table_map = "table_map", table_filter = "table_filter", table_reduce = "table_reduce",
  table_find = "table_find", table_contains = "table_contains", table_slice = "table_slice",
  table_merge = "table_merge", table_reverse = "table_reverse", table_unique = "table_unique",
  table_sum = "table_sum", table_keys = "table_keys", table_values = "table_values",
  table_count = "table_count",
  -- math & time
  abs = "abs", floor = "floor", ceil = "ceil", round = "round",
  min = "min", max = "max", time = "time",
  -- JSON
  json_encode = "json_encode", json_decode = "json_decode",
  -- Z-Index
  z_index = "z_index", z_index_next = "z_index_next",
  z_index_current = "z_index_current", z_index_release = "z_index_release",
  -- RBAC Permissions
  is_allowed = "is_allowed", isAllowed = "is_allowed",
}

M.DOTTED_BUILTINS = {
  ["string.len"] = "string_len",
  ["string.lower"] = "string_lower",
  ["string.upper"] = "string_upper",
  ["string.sub"] = "string_sub",
  ["string.find"] = "string_find",
  ["string.gsub"] = "string_gsub",
  ["string.rep"] = "string_rep",
  ["string.reverse"] = "string_reverse",
  ["string.format"] = "string_format",
  ["string.byte"] = "string_byte",
  ["string.char"] = "string_char",
  ["table.concat"] = "table_concat",
  ["table.insert"] = "table_insert",
  ["table.remove"] = "table_remove",
  ["table.sort"] = "table_sort",
  ["math.abs"] = "math_abs",
  ["math.floor"] = "math_floor",
  ["math.ceil"] = "math_ceil",
  ["math.round"] = "math_round",
  ["math.min"] = "math_min",
  ["math.max"] = "math_max",
  ["math.sqrt"] = "math_sqrt",
  ["math.pow"] = "math_pow",
  ["math.fmod"] = "math_fmod",
  ["math.random"] = "math_random",
  ["math.clamp"] = "math_clamp",
  ["os.time"] = "os_time",
}

M.BROWSER_GLOBALS = {
  window = true, document = true, console = true, navigator = true, location = true,
  history = true, localStorage = true, sessionStorage = true, Math = true, JSON = true,
  Date = true, Number = true, String = true, Boolean = true, Array = true, Object = true,
  Promise = true, URL = true, URLSearchParams = true, FormData = true, File = true,
  Blob = true, Intl = true, Error = true, Event = true, CustomEvent = true,
  alert = true, confirm = true, prompt = true, setTimeout = true, clearTimeout = true,
  setInterval = true, clearInterval = true, requestAnimationFrame = true,
  queueMicrotask = true, structuredClone = true, fetch = true,
  encodeURIComponent = true, decodeURIComponent = true, parseInt = true,
  parseFloat = true, isNaN = true, isFinite = true,
}

M.STRING_METHODS = {
  lower = "string_lower", upper = "string_upper", sub = "string_sub",
  find = "string_find", gsub = "string_gsub", rep = "string_rep",
  reverse = "string_reverse", len = "string_len", format = "string_format",
  byte = "string_byte",
}

local KEYWORDS = {
  ["and"] = true, ["break"] = true, ["do"] = true, ["else"] = true,
  ["elseif"] = true, ["end"] = true, ["false"] = true, ["for"] = true,
  ["function"] = true, ["if"] = true, ["in"] = true, ["local"] = true,
  ["nil"] = true, ["not"] = true, ["or"] = true, ["repeat"] = true,
  ["return"] = true, ["then"] = true, ["true"] = true, ["until"] = true,
  ["while"] = true,
}

-- Tokenizer for Lua + JSX handler arrow syntax
function M.tokenize(src, path)
  local tokens = {}
  local i = 1
  local len = #src
  while i <= len do
    local ch = src:sub(i, i)
    if ch == " " or ch == "\t" or ch == "\r" or ch == "\n" then
      i = i + 1
    elseif ch == "-" and src:sub(i, i + 1) == "--" then
      local eq = src:match("^%-%-%[(=*)%[", i)
      if eq then
        local close = src:find("]" .. eq .. "]", i + 4 + #eq, true)
        i = close and (close + 2 + #eq) or (len + 1)
      else
        local nl = src:find("\n", i + 2, true)
        i = nl and (nl + 1) or (len + 1)
      end
    elseif ch == "'" or ch == '"' then
      local q = ch
      local start = i
      i = i + 1
      local buf = {}
      while i <= len do
        local c = src:sub(i, i)
        if c == "\\" then
          -- Lua's escapes (LuaJIT 2.1): \n \t ..., \ddd, \xXX, \u{XXX}, \z
          local nxt = src:sub(i + 1, i + 1)
          local simple = { n = "\n", r = "\r", t = "\t", a = "\a", b = "\b", f = "\f", v = "\v", ["\n"] = "\n" }
          if simple[nxt] then
            buf[#buf + 1] = simple[nxt]
            i = i + 2
          elseif nxt:match("%d") then
            local digits = src:match("^%d%d?%d?", i + 1)
            buf[#buf + 1] = string.char(math.min(255, tonumber(digits)))
            i = i + 1 + #digits
          elseif nxt == "x" and src:match("^%x%x", i + 2) then
            buf[#buf + 1] = string.char(tonumber(src:sub(i + 2, i + 3), 16))
            i = i + 4
          elseif nxt == "u" and src:match("^{%x+}", i + 2) then
            local hex = src:match("^{(%x+)}", i + 2)
            local cp = tonumber(hex, 16)
            if cp < 0x80 then buf[#buf + 1] = string.char(cp)
            elseif cp < 0x800 then buf[#buf + 1] = string.char(0xC0 + math.floor(cp / 64), 0x80 + cp % 64)
            elseif cp < 0x10000 then buf[#buf + 1] = string.char(0xE0 + math.floor(cp / 4096), 0x80 + math.floor(cp / 64) % 64, 0x80 + cp % 64)
            else buf[#buf + 1] = string.char(0xF0 + math.floor(cp / 262144), 0x80 + math.floor(cp / 4096) % 64, 0x80 + math.floor(cp / 64) % 64, 0x80 + cp % 64) end
            i = i + 4 + #hex
          elseif nxt == "z" then
            local _, e = src:find("^%s*", i + 2)
            i = e + 1
          else
            buf[#buf + 1] = nxt
            i = i + 2
          end
        elseif c == q then
          i = i + 1
          break
        else
          buf[#buf + 1] = c
          i = i + 1
        end
      end
      tokens[#tokens + 1] = { type = "string", value = table.concat(buf), pos = start }
    elseif ch == "[" and src:match("^%[=*%[", i) then
      local start = i
      local eq = src:match("^%[(=*)%[", i)
      local body_start = i + 2 + #eq
      if src:sub(body_start, body_start) == "\n" then body_start = body_start + 1 end
      local close = src:find("]" .. eq .. "]", body_start, true)
      local val = close and src:sub(body_start, close - 1) or src:sub(body_start)
      i = close and (close + 2 + #eq) or (len + 1)
      tokens[#tokens + 1] = { type = "string", value = val, pos = start }
    elseif ch:match("[0-9]") or (ch == "." and src:sub(i + 1, i + 1):match("[0-9]")) then
      local start = i
      local _, e = src:find("^0[xX][0-9a-fA-F]+", i)
      if not e then _, e = src:find("^[0-9]*%.?[0-9]+[eE]?[+-]?[0-9]*", i) end
      tokens[#tokens + 1] = { type = "number", value = src:sub(start, e), pos = start }
      i = e + 1
    elseif ch:match("[A-Za-z_]") then
      local start = i
      local _, e = src:find("^[A-Za-z_][A-Za-z0-9_]*", i)
      local word = src:sub(start, e)
      if word == "async" or word == "await" then
        CompileError.raise("Do not use '" .. word .. "' in .lynl — server functions await automatically and external calls use call()", src, start, path)
      end
      if KEYWORDS[word] then
        tokens[#tokens + 1] = { type = "kw", value = word, pos = start }
      else
        tokens[#tokens + 1] = { type = "ident", value = word, pos = start }
      end
      i = e + 1
    else
      local three = src:sub(i, i + 2)
      local two = src:sub(i, i + 1)
      if three == "..." then
        tokens[#tokens + 1] = { type = "punct", value = "...", pos = i }
        i = i + 3
      elseif two == "=>" or two == "==" or two == "~=" or two == "!=" or two == "<=" or two == ">="
        or two == ".." or two == "//" or two == "+=" or two == "-=" or two == "&&" or two == "||" then
        tokens[#tokens + 1] = { type = "punct", value = two, pos = i }
        i = i + 2
      else
        tokens[#tokens + 1] = { type = "punct", value = ch, pos = i }
        i = i + 1
      end
    end
  end
  tokens[#tokens + 1] = { type = "eof", value = "", pos = len + 1 }
  return tokens
end

-- Transpile a Lua expression or handler into JS.
-- env = {
--   states = { x = true },
--   props = { name = true },
--   derived = { total = "qty * price" },
--   calls = { run_var = idx },
--   local_handlers = { inc = { params = {}, body = "..." } },
--   jsx_nodes = { [id] = node },
--   emit_jsx = function(node, env) -> js_str,
--   resolve_server_fn = function(name) -> fqn or nil,
--   in_handler = bool,
--   path = string,
--   src = string,
--   on_server_call = function(fqn),
--   on_nav = function(),
--   on_prop_read = function(name),
-- }
function M.transpile_expr(expr_code, env)
  local tokens = M.tokenize(expr_code, env.path)
  local pos = 1
  local RESERVED_OUTER = { s = "_l_s", p = "_l_p", e = "_l_e" }
  local function map_local(name)
    return RESERVED_OUTER[name] or name
  end

  local prop_ref = env.prop_ref or "p"
  local init_locals = {}
  if type(env.locals) == "table" then
    for k, v in pairs(env.locals) do
      init_locals[k] = type(v) == "string" and v or map_local(k)
    end
  end
  local locals_stack = { init_locals }
  local used_await = false
  local inlining = {}

  local function peek(off)
    return tokens[pos + (off or 0)] or tokens[#tokens]
  end

  local function consume()
    local t = tokens[pos]
    pos = pos + 1
    return t
  end

  local function match(typ, val)
    local t = peek()
    if t.type == typ and (val == nil or t.value == val) then
      pos = pos + 1
      return t
    end
    return nil
  end

  local function expect(typ, val)
    local t = match(typ, val)
    if not t then
      CompileError.raise(
        "Expected " .. tostring(val or typ) .. ", got '" .. tostring(peek().value) .. "'",
        expr_code, peek().pos, env.path
      )
    end
    return t
  end

  local function push_scope(names)
    local sc = {}
    for _, n in ipairs(names or {}) do sc[n] = map_local(n) end
    locals_stack[#locals_stack + 1] = sc
  end

  local function pop_scope()
    locals_stack[#locals_stack] = nil
  end

  local function local_js(name)
    for i = #locals_stack, 1, -1 do
      if locals_stack[i][name] then return locals_stack[i][name] end
    end
    return nil
  end

  local function is_local(name)
    return local_js(name) ~= nil
  end

  -- whether name is a local function, which is compiled to a const (a space can't be in a Lua name)
  local function is_const_local(name)
    for i = #locals_stack, 1, -1 do
      if locals_stack[i][name] then return locals_stack[i]["const " .. name] ~= nil end
    end
    return false
  end

  local function declare_local(name)
    local mapped = map_local(name)
    locals_stack[#locals_stack][name] = mapped
    locals_stack[#locals_stack]["const " .. name] = nil
    return mapped
  end

  local parse_expr
  local parse_block_stmts
  local parse_stmt

  local function is_number_js(js)
    return js:match("^%d+%.?%d*$") ~= nil or js:match("^%.%d+$") ~= nil
  end

  local function resolve_ident(name)
    if name:match("^__LYN_JSX_(%d+)__$") then
      local id = tonumber(name:match("^__LYN_JSX_(%d+)__$"))
      local node = env.jsx_nodes and env.jsx_nodes[id]
      if node and env.emit_jsx then
        local merged = {}
        for _, scope in ipairs(locals_stack) do
          for k, v in pairs(scope) do
            if not k:find(" ", 1, true) then
              merged[k] = v
              merged["const " .. k] = scope["const " .. k] -- (an inner local isn't an outer local function)
            end
          end
        end
        local child_env = {}
        for k, v in pairs(env) do child_env[k] = v end
        child_env.locals = merged
        return env.emit_jsx(node, child_env)
      end
      return "null"
    end
    local mapped_local = local_js(name)
    if mapped_local then
      return mapped_local
    end
    if env.states and env.states[name] then
      return "s." .. name
    end
    if env.derived and env.derived[name] and not inlining[name] then
      inlining[name] = true
      local sub_js, sub_await = M.transpile_expr(env.derived[name], env)
      if sub_await then used_await = true end
      inlining[name] = nil
      return "(" .. sub_js .. ")"
    end
    if env.props and env.props[name] then
      if env.on_prop_read then env.on_prop_read(name) end
      return prop_ref .. "." .. name
    end
    if env.calls and env.calls[name] ~= nil then
      return "((...__a)=>s.__call(" .. tostring(env.calls[name]) .. ",...__a))"
    end
    if env.local_handlers and env.local_handlers[name] then
      local lh = env.local_handlers[name]
      if lh.js_expr then
        if lh.is_async then used_await = true end
        return lh.js_expr
      end
    end
    if M.BROWSER_GLOBALS[name] then
      return name
    end
    if M.BUILTINS[name] then
      return "__pe.php." .. M.BUILTINS[name]
    end
    if name == "math" or name == "string" or name == "table" or name == "os" or name == "Page" or name == "navigate" then
      return name
    end
    if env.resolve_server_fn and env.resolve_server_fn(name) then
      return name
    end
    -- Treat unknown top-level variable as prop fallback so closure captures work
    if env.on_prop_read then env.on_prop_read(name) end
    return prop_ref .. "." .. name
  end

  -- Check if current position starts an arrow function: () => ..., (a, b) => ..., a => ...
  local function looks_like_arrow()
    if peek().type == "ident" and peek(1).type == "punct" and peek(1).value == "=>" then
      return "single"
    end
    if peek().type == "punct" and peek().value == "(" then
      local j = 1
      while true do
        local t = peek(j)
        if t.type == "eof" then return nil end
        if t.type == "punct" and t.value == ")" then
          if peek(j + 1).type == "punct" and peek(j + 1).value == "=>" then
            return "paren"
          end
          return nil
        elseif t.type == "ident" or (t.type == "punct" and t.value == ",") then
          j = j + 1
        else
          return nil
        end
      end
    end
    return nil
  end

  local function parse_arrow_body(params)
    push_scope(params)
    local prev_await = used_await
    used_await = false
    local body_js
    if match("punct", "{") then
      local stmts = {}
      while not match("punct", "}") do
        if peek().type == "eof" then
          CompileError.raise("Unterminated arrow function body", expr_code, peek().pos, env.path)
        end
        stmts[#stmts + 1] = parse_stmt()
        match("punct", ";")
      end
      body_js = "{" .. table.concat(stmts, ";") .. "}"
    else
      -- Check for assignment inside single-expression arrow: () => count = count + 1
      local saved = pos
      local st = parse_stmt(true)
      body_js = "{" .. st .. "}"
      if saved == pos then
        body_js = "{}"
      end
    end
    local fn_async = used_await
    used_await = prev_await
    pop_scope()
    local mapped_params = {}
    for idx, pname in ipairs(params) do mapped_params[idx] = map_local(pname) end
    local prefix = fn_async and "async " or ""
    return prefix .. "(" .. table.concat(mapped_params, ",") .. ")=>" .. body_js
  end

  local function parse_lua_function()
    expect("punct", "(")
    local params = {}
    local js_params = {}
    if not match("punct", ")") then
      repeat
        if match("punct", "...") then
          params[#params + 1] = "__varargs"
          js_params[#js_params + 1] = "...__varargs"
          break
        end
        local id = expect("ident").value
        params[#params + 1] = id
        js_params[#js_params + 1] = map_local(id)
      until not match("punct", ",")
      expect("punct", ")")
    end
    push_scope(params)
    local prev_await = used_await
    used_await = false
    local stmts = parse_block_stmts({ ["end"] = true })
    expect("kw", "end")
    local fn_async = used_await
    used_await = prev_await
    pop_scope()
    local prefix = fn_async and "async " or ""
    return prefix .. "(" .. table.concat(js_params, ",") .. ")=>{" .. table.concat(stmts, ";") .. "}"
  end

  -- A JS object literal keeps a table's keys in their order only when none of them is integer-like (JS lists
  -- those first): such literals, and lists, stay plain JS; any other table is built by __pe.php.lua_table()
  local function plain_key(k)
    return not k:match("^%-?%d+$") and k ~= "__proto__"
  end

  local function parse_table_literal()
    expect("punct", "{")
    local items = {}       -- { key_js or nil, value_js, plain_name or nil }
    local has_map = false
    local has_array = false
    local all_plain = true
    while not match("punct", "}") do
      if peek().type == "eof" then
        CompileError.raise("Unterminated table literal", expr_code, peek().pos, env.path)
      end
      if peek().type == "punct" and peek().value == "[" then
        has_map = true
        consume()
        local kt = peek()
        local k = parse_expr()
        expect("punct", "]")
        expect("punct", "=")
        local v = parse_expr()
        local name = nil
        if kt.type == "string" and k == json.encode(kt.value) and plain_key(kt.value) then
          name = kt.value
        else
          all_plain = false
        end
        items[#items + 1] = { key = k, value = v, name = name }
      elseif peek().type == "ident" and peek(1).type == "punct" and peek(1).value == "=" then
        has_map = true
        local k = consume().value
        consume() -- =
        local v = parse_expr()
        if not plain_key(k) then all_plain = false end
        items[#items + 1] = { key = json.encode(k), value = v, name = k }
      else
        has_array = true
        items[#items + 1] = { value = parse_expr() }
      end
      if not (match("punct", ",") or match("punct", ";")) then
        expect("punct", "}")
        break
      end
    end
    if not has_map then
      local vals = {}
      for i, it in ipairs(items) do vals[i] = it.value end
      return "[" .. table.concat(vals, ",") .. "]"
    end
    if not has_array and all_plain then
      local seen, parts = {}, {}
      for _, it in ipairs(items) do
        if seen[it.name] then all_plain = false end
        seen[it.name] = true
        -- a nil value adds no key
        if it.value ~= "null" then parts[#parts + 1] = json.encode(it.name) .. ":" .. it.value end
      end
      if all_plain then return "{" .. table.concat(parts, ",") .. "}" end
    end
    local pairs_js = {}
    for i, it in ipairs(items) do
      pairs_js[i] = "[" .. (it.key or "null") .. "," .. it.value .. "]"
    end
    return "__pe.php.lua_table([" .. table.concat(pairs_js, ",") .. "])"
  end

  local function parse_call_args()
    local args = {}
    if peek().type == "string" then
      args[1] = json.encode(consume().value)
      return args
    elseif peek().type == "punct" and peek().value == "{" then
      args[1] = parse_table_literal()
      return args
    end
    expect("punct", "(")
    if not match("punct", ")") then
      repeat
        args[#args + 1] = parse_expr()
      until not match("punct", ",")
      expect("punct", ")")
    end
    return args
  end

  local function parse_primary()
    local arrow_kind = looks_like_arrow()
    if arrow_kind == "single" then
      local p = consume().value
      expect("punct", "=>")
      return parse_arrow_body({ p }), nil
    elseif arrow_kind == "paren" then
      expect("punct", "(")
      local params = {}
      if not match("punct", ")") then
        repeat
          params[#params + 1] = expect("ident").value
        until not match("punct", ",")
        expect("punct", ")")
      end
      expect("punct", "=>")
      return parse_arrow_body(params), nil
    end

    local t = peek()
    if t.type == "number" then
      consume()
      return t.value, nil
    elseif t.type == "string" then
      consume()
      return json.encode(t.value), nil
    elseif t.type == "kw" and t.value == "nil" then
      consume()
      return "null", nil
    elseif t.type == "kw" and (t.value == "true" or t.value == "false") then
      consume()
      return t.value, nil
    elseif t.type == "kw" and t.value == "function" then
      consume()
      return parse_lua_function(), nil
    elseif t.type == "punct" and t.value == "{" then
      return parse_table_literal(), nil
    elseif t.type == "punct" and t.value == "(" then
      consume()
      local inner = parse_expr()
      expect("punct", ")")
      return "(" .. inner .. ")", nil
    elseif t.type == "ident" then
      consume()
      return resolve_ident(t.value), t.value
    else
      CompileError.raise("Unexpected token '" .. tostring(t.value) .. "' in expression", expr_code, t.pos, env.path)
    end
  end

  local function parse_postfix()
    local expr, raw_ident = parse_primary()
    local dotted_name = raw_ident
    local root_direct = raw_ident ~= nil and (M.BROWSER_GLOBALS[raw_ident] or is_local(raw_ident))
    while true do
      if match("punct", ".") then
        local field = expect("ident").value
        local next_dotted = dotted_name and (dotted_name .. "." .. field) or nil
        if next_dotted and M.DOTTED_BUILTINS[next_dotted] then
          expr = "__pe.php." .. M.DOTTED_BUILTINS[next_dotted]
          dotted_name = next_dotted
        elseif next_dotted == "math.pi" then
          expr = "Math.PI"
          dotted_name = nil
        elseif next_dotted == "math.huge" then
          expr = "Infinity"
          dotted_name = nil
        elseif next_dotted == "Page.title" or next_dotted == "Page.head" or next_dotted == "Page.path" or next_dotted == "Page.redirect" then
          expr = next_dotted
          dotted_name = next_dotted
        else
          -- Direct property access for browser DOM objects, locals, assignment targets, or method calls
          local nxt = peek()
          local is_assign = nxt.type == "punct" and nxt.value == "="
          local is_call = (nxt.type == "punct" and (nxt.value == "(" or nxt.value == "{")) or nxt.type == "string"
          if root_direct or is_assign then
            expr = expr .. "." .. field
          elseif is_call then
            expr = expr .. "?." .. field
          else
            expr = "(" .. expr .. "?." .. field .. ")"
          end
          dotted_name = next_dotted
        end
      elseif match("punct", "[") then
        local key = parse_expr()
        expect("punct", "]")
        expr = "__pe.php.lua_index(" .. expr .. "," .. key .. ")"
        dotted_name = nil
      elseif match("punct", ":") then
        local method = expect("ident").value
        local args = parse_call_args()
        if M.STRING_METHODS[method] then
          local all_args = { expr }
          for _, a in ipairs(args) do all_args[#all_args + 1] = a end
          expr = "__pe.php." .. M.STRING_METHODS[method] .. "(" .. table.concat(all_args, ",") .. ")"
        else
          expr = expr .. "." .. method .. "(" .. table.concat(args, ",") .. ")"
        end
        dotted_name = nil
      elseif peek().type == "punct" and (peek().value == "(" or peek().value == "{") or peek().type == "string" then
        local args = parse_call_args()
        -- Special framework calls
        if dotted_name == "navigate" then
          local u = args[1] or '""'
          local o = args[2]
          expr = o and ("window.__lyn.navigate(" .. u .. "," .. o .. ")") or ("window.__lyn.navigate(" .. u .. ")")
        elseif dotted_name == "Page.title" then
          expr = "(document.title=__pe.php.strval(" .. (args[1] or '""') .. "))"
        elseif dotted_name == "Page.head" then
          expr = "window.__lyn.head(" .. (args[1] or '""') .. ")"
        elseif dotted_name == "Page.path" then
          if env.on_nav then env.on_nav() end
          expr = "location.pathname"
        elseif dotted_name == "Page.redirect" then
          expr = "window.__lyn.navigate(" .. (args[1] or '"/"') .. ",{replace:true})"
        elseif dotted_name and env.calls and env.calls[dotted_name] ~= nil then
          expr = "s.__call(" .. tostring(env.calls[dotted_name]) .. (#args > 0 and ("," .. table.concat(args, ",")) or "") .. ")"
        elseif dotted_name and env.local_handlers and env.local_handlers[dotted_name] then
          local lh = env.local_handlers[dotted_name]
          if lh.is_async then used_await = true end
          local call_code = "(" .. lh.js_expr .. ")(" .. table.concat(args, ",") .. ")"
          expr = lh.is_async and ("(await " .. call_code .. ")") or call_code
        elseif dotted_name and not M.BUILTINS[dotted_name] and not M.DOTTED_BUILTINS[dotted_name]
          and not M.BROWSER_GLOBALS[dotted_name] and not is_local(dotted_name)
          and env.resolve_server_fn then
          local fqn = env.resolve_server_fn(dotted_name)
          if fqn then
            if env.on_server_call then env.on_server_call(fqn) end
            if env.in_handler then
              used_await = true
              expr = "(await window.__lyn.callServer(" .. json.encode(fqn) .. ",[" .. table.concat(args, ",") .. "]))"
            else
              expr = "window.__lyn.serverValue(" .. json.encode(fqn) .. ",[" .. table.concat(args, ",") .. "])"
            end
          else
            expr = expr .. "(" .. table.concat(args, ",") .. ")"
          end
        else
          expr = expr .. "(" .. table.concat(args, ",") .. ")"
        end
        dotted_name = nil
      else
        break
      end
    end
    return expr
  end

  local function parse_unary()
    if match("kw", "not") or match("punct", "!") then
      return "(!__pe.php.lua_bool(" .. parse_unary() .. "))"
    elseif match("punct", "#") then
      return "__pe.php.lua_len(" .. parse_unary() .. ")"
    elseif match("punct", "-") then
      return "(-(" .. parse_unary() .. "))"
    end
    return parse_postfix()
  end

  local function parse_pow()
    local left = parse_unary()
    if match("punct", "^") then
      return "Math.pow(" .. left .. "," .. parse_pow() .. ")"
    end
    return left
  end

  local function parse_mul()
    local left = parse_pow()
    while true do
      if match("punct", "*") then
        left = "(" .. left .. "*" .. parse_pow() .. ")"
      elseif match("punct", "/") then
        left = "(" .. left .. "/" .. parse_pow() .. ")"
      elseif match("punct", "//") then
        left = "Math.floor(" .. left .. "/" .. parse_pow() .. ")"
      elseif match("punct", "%") then
        left = "__pe.php.lua_mod(" .. left .. "," .. parse_pow() .. ")"
      else
        break
      end
    end
    return left
  end

  local function parse_add()
    local left = parse_mul()
    while true do
      if match("punct", "+") then
        local right = parse_mul()
        if is_number_js(left) and is_number_js(right) then
          left = "(" .. left .. "+" .. right .. ")"
        else
          left = "__pe.php.lua_add(" .. left .. "," .. right .. ")"
        end
      elseif match("punct", "-") then
        left = "(" .. left .. "-" .. parse_mul() .. ")"
      else
        break
      end
    end
    return left
  end

  local function parse_concat()
    local left = parse_add()
    if match("punct", "..") then
      return "__pe.php.lua_concat(" .. left .. "," .. parse_concat() .. ")"
    end
    return left
  end

  local function parse_cmp()
    local left = parse_concat()
    while true do
      if match("punct", "==") then
        local right = parse_concat()
        -- x == nil: a missing key reads as undefined in JS, nil all the same
        left = "(" .. left .. ((left == "null" or right == "null") and "==" or "===") .. right .. ")"
      elseif match("punct", "~=") or match("punct", "!=") then
        local right = parse_concat()
        left = "(" .. left .. ((left == "null" or right == "null") and "!=" or "!==") .. right .. ")"
      elseif match("punct", "<=") then
        left = "(" .. left .. "<=" .. parse_concat() .. ")"
      elseif match("punct", ">=") then
        left = "(" .. left .. ">=" .. parse_concat() .. ")"
      elseif match("punct", "<") then
        left = "(" .. left .. "<" .. parse_concat() .. ")"
      elseif match("punct", ">") then
        left = "(" .. left .. ">" .. parse_concat() .. ")"
      else
        break
      end
    end
    return left
  end

  local function parse_and()
    local left = parse_cmp()
    while match("kw", "and") or match("punct", "&&") do
      local right = parse_cmp()
      left = "((__v=>__pe.php.lua_bool(__v)?(" .. right .. "):__v)(" .. left .. "))"
    end
    return left
  end

  local function parse_or()
    local left = parse_and()
    while match("kw", "or") or match("punct", "||") do
      local right = parse_and()
      left = "((__v=>__pe.php.lua_bool(__v)?__v:(" .. right .. "))(" .. left .. "))"
    end
    return left
  end

  parse_expr = function()
    local left = parse_or()
    -- Optional JS-style ternary inside expressions: cond ? a : b
    if match("punct", "?") then
      local t_branch = parse_expr()
      expect("punct", ":")
      local f_branch = parse_expr()
      return "(__pe.php.lua_bool(" .. left .. ")?(" .. t_branch .. "):(" .. f_branch .. "))"
    end
    return left
  end

  -- Parse a Lua statement (for handler bodies and local functions)
  parse_stmt = function(allow_bare_expr)
    local t = peek()
    if match("kw", "local") then
      if match("kw", "function") then
        local name = expect("ident").value
        local jname = declare_local(name)
        locals_stack[#locals_stack]["const " .. name] = "const"
        local fn_js = parse_lua_function()
        return "const " .. jname .. "=" .. fn_js
      end
      local names = {}
      repeat
        names[#names + 1] = expect("ident").value
      until not match("punct", ",")
      local vals = {}
      if match("punct", "=") then
        repeat
          vals[#vals + 1] = parse_expr()
        until not match("punct", ",")
      end
      local decls = {}
      for idx, name in ipairs(names) do
        local jname = declare_local(name)
        decls[#decls + 1] = "let " .. jname .. "=" .. (vals[idx] or "null")
      end
      return table.concat(decls, ";")
    elseif match("kw", "return") then
      local nxt = peek()
      if nxt.type == "eof" or nxt.value == "end" or nxt.value == "else" or nxt.value == "elseif" or nxt.value == ";" or nxt.value == "}" then
        return "return"
      end
      return "return " .. parse_expr()
    elseif match("kw", "break") then
      return "break"
    elseif match("kw", "if") then
      local cond = parse_expr()
      expect("kw", "then")
      push_scope()
      local then_stmts = parse_block_stmts({ ["elseif"] = true, ["else"] = true, ["end"] = true })
      pop_scope()
      local js = "if(__pe.php.lua_bool(" .. cond .. ")){" .. table.concat(then_stmts, ";") .. "}"
      while match("kw", "elseif") do
        local c2 = parse_expr()
        expect("kw", "then")
        push_scope()
        local b2 = parse_block_stmts({ ["elseif"] = true, ["else"] = true, ["end"] = true })
        pop_scope()
        js = js .. "else if(__pe.php.lua_bool(" .. c2 .. ")){" .. table.concat(b2, ";") .. "}"
      end
      if match("kw", "else") then
        push_scope()
        local b3 = parse_block_stmts({ ["end"] = true })
        pop_scope()
        js = js .. "else{" .. table.concat(b3, ";") .. "}"
      end
      expect("kw", "end")
      return js
    elseif match("kw", "while") then
      local cond = parse_expr()
      expect("kw", "do")
      push_scope()
      local body = parse_block_stmts({ ["end"] = true })
      pop_scope()
      expect("kw", "end")
      return "while(__pe.php.lua_bool(" .. cond .. ")){" .. table.concat(body, ";") .. "}"
    elseif match("kw", "for") then
      local v1 = expect("ident").value
      if match("punct", "=") then
        local start_e = parse_expr()
        expect("punct", ",")
        local stop_e = parse_expr()
        local step_e = match("punct", ",") and parse_expr() or "1"
        expect("kw", "do")
        push_scope({ v1 })
        local jv1 = map_local(v1)
        local body = parse_block_stmts({ ["end"] = true })
        pop_scope()
        expect("kw", "end")
        return "for(let " .. jv1 .. "=" .. start_e .. ",__st=" .. step_e .. ";__st>=0?" .. jv1 .. "<=" .. stop_e .. ":" .. jv1 .. ">=" .. stop_e .. ";" .. jv1 .. "+=__st){" .. table.concat(body, ";") .. "}"
      else
        local v2 = match("punct", ",") and expect("ident").value or "__val"
        expect("kw", "in")
        local iter_fn = expect("ident").value
        expect("punct", "(")
        local target = parse_expr()
        expect("punct", ")")
        expect("kw", "do")
        push_scope({ v1, v2 })
        local jv1, jv2 = map_local(v1), map_local(v2)
        local body = parse_block_stmts({ ["end"] = true })
        pop_scope()
        expect("kw", "end")
        -- ipairs: t[1], t[2], ... up to the first nil; pairs: every key (a list's are 1..n), maps in their order
        local iter = iter_fn == "ipairs" and "lua_ipairs" or "lua_pairs"
        return "for(let [" .. jv1 .. "," .. jv2 .. "] of __pe.php." .. iter .. "(" .. target .. ")){" .. table.concat(body, ";") .. "}"
      end
    end

    -- Assignment or expression statement
    -- Parse LHS target: ident (.field | [idx])*
    local saved = pos
    if t.type == "ident" then
      local base_name = consume().value
      local base_js = resolve_ident(base_name)
      local chain = {}
      local is_lhs_chain = true
      while true do
        if match("punct", ".") then
          local f = expect("ident").value
          chain[#chain + 1] = { kind = "dot", key = f }
        elseif match("punct", "[") then
          local k = parse_expr()
          expect("punct", "]")
          chain[#chain + 1] = { kind = "index", key = k }
        else
          break
        end
      end

      if match("punct", "=") then
        local rhs = parse_expr()
        if #chain == 0 then
          return base_js .. "=" .. rhs
        else
          -- A browser global's property (document.title = ...) or a framework name's: plain JS
          if base_js == base_name and not is_local(base_name) then
            local obj = base_js
            for idx = 1, #chain do
              local seg = chain[idx]
              obj = obj .. (seg.kind == "dot" and ("." .. seg.key) or ("[" .. seg.key .. "]"))
            end
            return obj .. "=" .. rhs
          end
          -- A table's key: Lua's rules (nil removes it, a list given another key becomes a map), and the
          -- table stored back where it came from when it is a variable, state or a prop
          local keys = {}
          for idx, seg in ipairs(chain) do
            keys[idx] = seg.kind == "dot" and json.encode(seg.key) or seg.key
          end
          local put = "__pe.php.lua_put(" .. base_js .. ",[" .. table.concat(keys, ",") .. "]," .. rhs .. ")"
          local assignable = (base_js:match("^[%a_][%w_]*$") and not is_const_local(base_name))
            or base_js:match("^s%.[%a_][%w_]*$") or base_js:match("^" .. prop_ref .. "%.[%a_][%w_]*$")
          if assignable then
            return base_js .. "=" .. put
          end
          return put
        end
      elseif match("punct", "+=") then
        local rhs = parse_expr()
        return base_js .. "=__pe.php.lua_add(" .. base_js .. "," .. rhs .. ")"
      elseif match("punct", "-=") then
        local rhs = parse_expr()
        return base_js .. "=(" .. base_js .. ")-(" .. rhs .. ")"
      end
      -- Not an assignment: backtrack and parse as normal expression
      pos = saved
    end

    local e = parse_expr()
    if allow_bare_expr then return e end
    return e
  end

  parse_block_stmts = function(stop_kws)
    local stmts = {}
    while true do
      local t = peek()
      if t.type == "eof" then break end
      if t.type == "kw" and stop_kws[t.value] then break end
      stmts[#stmts + 1] = parse_stmt()
      match("punct", ";")
    end
    return stmts
  end

  local result_js = parse_expr()
  return result_js, used_await
end

-- Compile an event handler attribute expression into `(s, p, e) => ...`
function M.transpile_handler(expr_code, env)
  local h_env = str.merge(env, { in_handler = true })
  local trimmed = str.trim(expr_code)

  -- If referencing a local handler directly by name: onClick={inc}
  if trimmed:match("^[A-Za-z_][A-Za-z0-9_]*$") and env.local_handlers and env.local_handlers[trimmed] then
    local lh = env.local_handlers[trimmed]
    local async_kw = lh.is_async and "async " or ""
    local await_kw = lh.is_async and "await " or ""
    return async_kw .. "(s,p,e)=>{return " .. await_kw .. "(" .. lh.js_expr .. ")(e);}", lh.is_async
  end

  -- If referencing a call() trigger directly: onClick={run}
  if trimmed:match("^[A-Za-z_][A-Za-z0-9_]*$") and env.calls and env.calls[trimmed] ~= nil then
    return "(s,p,e)=>{s.__call(" .. tostring(env.calls[trimmed]) .. ");}", false
  end

  -- If referencing a component prop handler directly: onClick={on_click}
  if trimmed:match("^[A-Za-z_][A-Za-z0-9_]*$") and env.props and env.props[trimmed] then
    if env.on_prop_read then env.on_prop_read(trimmed) end
    local pref = env.prop_ref or "p"
    return "(s,p,e)=>{if(typeof " .. pref .. "." .. trimmed .. "==='function')return " .. pref .. "." .. trimmed .. "(e);}", false
  end

  -- Standard arrow or Lua function expression
  local fn_js, used_await = M.transpile_expr(trimmed, h_env)
  local is_async = fn_js:sub(1, 6) == "async " or used_await
  local async_kw = is_async and "async " or ""
  local await_kw = is_async and "await " or ""
  return async_kw .. "(s,p,e)=>{return " .. await_kw .. "(" .. fn_js .. ")(e);}", is_async
end

return M
