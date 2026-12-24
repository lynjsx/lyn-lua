-- Compiles one component: its body (followed by lyn.compiler.body_flow) and markup into server Lua that renders it
-- and the JavaScript that updates it in the browser.
--
-- A component is one of two kinds. Usually its markup stays and only the places that read state change: a text, an
-- attribute, a {...} with markup. When which `return` runs depends on state, everything it returns from there on is
-- one block: the browser runs the same conditions and renders the return they pick.
--
-- What the browser gets of the server's values is listed per place ("needs", see lyn.runtime.component_context): a
-- value is sent when a place that was rendered reads it, and, under a condition only the server decides, when the
-- server says so.
local Flow = require("lyn.compiler.body_flow")
local Parser = require("lyn.compiler.body_parser")
local LuaToJs = require("lyn.compiler.lua_to_js")
local Analyzer = require("lyn.compiler.analyzer")
local CompileError = require("lyn.compiler.compile_error")
local json = require("lyn.util.json")
local str = require("lyn.util.str")

local M = {}

-- A Lua string literal on one line (see file_compiler)
local function lq(s)
  return (string.format("%q", tostring(s)):gsub("\\\n", "\\n"):gsub("\r", "\\r"))
end

-- A newline inside code put in the place of other code: not a line of the source (see body_lines)
local INNER_NEWLINE = "\2\n"
local MAX_VALUES = 4000 -- values put into one place's code: more means the same conditions again and again

local EVENT_ALIASES = { doubleclick = "dblclick" }
local function dom_event_name(attr_name)
  local ev = attr_name:sub(3):lower()
  return EVENT_ALIASES[ev] or ev
end

-- An element attribute's browser value, as lyn.runtime.html.attribute() writes it on the server: Lua truthiness
-- for boolean attributes, numbers as tostring() writes them, class/style tables (see lua_attr in runtime/lua.js).
-- key (the list key) and html (trusted markup) keep their value.
local function lua_attr_js(name, js)
  if name == "key" or name == "html" then return js end
  return "__pe.php.lua_attr(" .. json.encode(name) .. "," .. js .. ")"
end

local function is_event_attr(name) return name:match("^on[A-Z]") ~= nil end

-- Says in the compiled Lua that what follows stands on this line of the source: aligned_lines (file_compiler) breaks
-- the line there, so that an error in an expression names its own line and not the one its markup begins on
local MARK = "\5%d+\5"
local function on_line(line, code) return line and "\5" .. line .. "\5" .. code or code end
M.on_line = on_line

-- The code of a {...} with its markup as emit(id) gives it. The line breaks that hold the place of an element's lines
-- (jsx_parser) go: what comes after the element says its line itself.
function M.with_markup(code, jsx_nodes, src, emit)
  return (code:gsub("__LYN_JSX_(%d+)__(\n*)", function(id, breaks)
    local node = jsx_nodes[tonumber(id)]
    local _, own = src:sub(node.start_offset, node.end_offset):gsub("\n", "")
    if own == 0 then return emit(node.id) .. breaks end
    return emit(node.id) .. on_line((CompileError.line_col(src, node.end_offset)), "") .. breaks:sub(own + 1)
  end))
end

-- Lua code on one line, without its comments
local function one_line(code)
  code = code:gsub(MARK, "")
  if not code:find("\n", 1, true) and not code:find("--", 1, true) then return code end
  local out = {}
  for _, t in ipairs(Parser.lex(code)) do
    if t.t == "str" and t.v:find("\n", 1, true) then
      local fn = loadstring("return " .. t.v)
      out[#out + 1] = fn and lq(fn()) or t.v
    elseif t.t ~= "eof" then
      out[#out + 1] = t.v
    end
  end
  return table.concat(out, " ")
end

-- A table of compile-time data as a Lua constructor
local function literal(v)
  if type(v) ~= "table" then return type(v) == "string" and lq(v) or tostring(v) end
  local out, n = {}, #v
  for i = 1, n do out[i] = literal(v[i]) end
  local keys = {}
  for k in pairs(v) do
    if not (type(k) == "number" and k >= 1 and k <= n) then keys[#keys + 1] = k end
  end
  table.sort(keys, function(a, b) return tostring(a) < tostring(b) end)
  for _, k in ipairs(keys) do out[#out + 1] = "[" .. (type(k) == "number" and k or lq(k)) .. "]=" .. literal(v[k]) end
  return "{" .. table.concat(out, ",") .. "}"
end

local function count_newlines(s) local _, n = s:gsub("\n", "") return n end

-- The body with its edits: code put in keeps no line of its own (aligned_lines in file_compiler does the rest)
local function apply_edits(body, edits)
  local points, covered, after_at = {}, {}, {}
  local function add(at, class, size, text, from) points[#points + 1] = { at = at, class = class, size = size, text = text, seq = #points, from = from } end
  for _, e in ipairs(edits) do
    if e.k == "replace" then covered[#covered + 1] = e end
  end
  table.sort(covered, function(a, b) if a.from ~= b.from then return a.from < b.from end return a.to > b.to end)
  local function hidden(e, from, to)
    for _, c in ipairs(covered) do
      if c ~= e and c.from <= from and c.to >= to and not (c.from == from and c.to == to) then return true end
    end
    return false
  end
  for _, e in ipairs(edits) do
    if not hidden(e, e.from, e.to) then
      if e.k == "replace" then
        add(e.from, 4, 0, e.text, e)
      elseif e.k == "around" then
        add(e.from, 3, -(e.to - e.from), e.pre)
        add(e.to + 1, 1, e.to - e.from, e.post)
      elseif e.k == "after" then
        -- behind the statement's own `;` when it has one (never two: an empty statement isn't Lua 5.1)
        local at = body:match("^[ \t]*;()", e.to + 1) or e.to + 1
        add(at, 2, 0, ((at > e.to + 1 or after_at[at]) and " " or "; ") .. e.text)
        after_at[at] = true
      elseif e.k == "before" then
        add(e.from, 2.5, 0, e.text .. " ")
      end
    end
  end
  table.sort(points, function(a, b)
    if a.at ~= b.at then return a.at < b.at end
    if a.class ~= b.class then return a.class < b.class end
    if a.size ~= b.size then return a.size < b.size end
    return a.seq < b.seq
  end)
  local out, at = {}, 1
  for _, p in ipairs(points) do
    if p.at >= at then
      out[#out + 1] = body:sub(at, p.at - 1)
      at = p.at
    end
    out[#out + 1] = (p.text:gsub("\n", INNER_NEWLINE))
    if p.from then
      -- what was replaced keeps its lines
      out[#out + 1] = ("\n"):rep(count_newlines(body:sub(p.from.from, p.from.to)))
      at = math.max(at, p.from.to + 1)
    end
  end
  out[#out + 1] = body:sub(at)
  local lines = str.split(table.concat(out):gsub(INNER_NEWLINE, "\2"), "\n")
  for i, l in ipairs(lines) do lines[i] = l:gsub("\2", "\n") end
  return lines
end

-- C: { fn, jsx_nodes, src, path, resolve_server_fn, resolve_component, known_component(name) -> true|false|nil,
--      local_components = { [name] = fn }, is_stateful(fn), server_functions }
-- Returns { interactive, lines (the body's), prologue, needs, fields (the JS registration's), mappings }
function M.compile(C)
  local fn, jsx_nodes, src, path = C.fn, C.jsx_nodes, C.src, C.path
  local body = fn.body

  local function body_line(pos) return fn.start_line + CompileError.line_col(body, pos) end
  local function raise(msg, pos)
    local line, col = CompileError.line_col(body, pos)
    local err = CompileError.new(msg, path, fn.start_line + line, col)
    err.located = true -- (not a position in the piece of code lua_to_js is reading)
    error(err, 0)
  end
  local function raise_at(msg, offset)
    local line, col = CompileError.line_col(src, offset or fn.start_offset)
    local err = CompileError.new(msg, path, line, col)
    err.located = true
    error(err, 0)
  end
  local function line_at(offset) return offset and (CompileError.line_col(src, offset)) or nil end
  local function attr_line(a) return line_at((a.expr and a.expr.offset) or a.offset) end

  local params = {}
  for _, p in ipairs(fn.params) do params[#params + 1] = p.name end
  local A = Flow.analyze({
    body = body, params = params, jsx_nodes = jsx_nodes, raise = raise,
    is_server_fn = function(name) return C.resolve_server_fn(name) ~= nil end,
  })
  if not A then return nil end -- not Lua: its own error says so, when the compiled file is loaded

  local interactive = A.interactive
  local statement_markup = {} -- JSX in statements other than return, by node
  for _, m in ipairs(A.markup) do statement_markup[jsx_nodes[m.id]] = m.id end

  -- ---------------------------------------------------------------------------------------------------------------
  -- Which part of the body the browser runs: from the first `if` (or return) that depends on state and returns

  local function reactive_return(item)
    if item.t == "ret" or item.t == "loop" then return item.dep end
    if item.t ~= "if" then return false end
    if item.dep and item.has_ret then return true end
    for _, b in ipairs(item.branches) do
      for _, i in ipairs(b.flow) do if reactive_return(i) then return true end end
    end
    return false
  end

  local P -- what one pass over the component collects (markup the browser renders may turn out later: see the end)

  local function new_pass()
    P = {
      edits = {}, events = {}, texts = {}, attrs = {}, blocks = {}, handlers = {}, mappings = {},
      need = { e = {}, t = {}, b = {}, h = {} }, always = {},
      keys = {}, versions = {}, free = {}, leaves = {}, leaf_ids = {}, equal_ids = {}, bools = {}, atoms = {}, n_atoms = 0, dry = {}, slots = {}, n_slots = 0, conds = 0, parts = {}, marks = 0, marked = {},
      n_el = 0, n_text = 0, n_block = 0, n_handler = 0, nav = false, values = 0, in_progress = {}, kept_fns = {},
    }
    for _, e in ipairs(A.edits) do P.edits[#P.edits + 1] = e end
  end

  local function edit(e) P.edits[#P.edits + 1] = e end
  local function around(node, pre, post) edit({ k = "around", from = node.s, to = node.e, pre = pre, post = post }) end

  local code_text = function(node, text) return (text or body):sub(node.s, node.e) end

  local make_env, value_js, cond_js, leaf_of, lua_text, emit_lua, emit_js, expression_js, reach_need, split_groups

  -- A server value's name in the island's props
  local function static_key(v, ret)
    local key = P.keys[v]
    if not key then
      local var = v.var
      local n = P.versions[var] or 0
      P.versions[var] = n + 1
      key = (A.free[var.name] and var.key == var.name) and (var.name .. "$$0") or var.key
      if n > 0 then key = key .. "$" .. (n + 1) end
      P.keys[v] = key
      if v.wrap then
        around(v.wrap, "__pe:keep(" .. lq(key) .. ", ", ")")
      elseif v.param then
        if v.changed then
          edit({ k = "after", from = v.pos, to = v.pos, text = "__pe:keep(" .. lq(key) .. ", " .. var.name .. ");" })
        else
          P.free[#P.free + 1] = { key = key, name = var.name }
        end
      elseif not v.loop then
        edit({ k = "after", from = v.pos, to = v.pos, text = "__pe:keep(" .. lq(key) .. ", " .. var.name .. ");" })
      end
    end
    if v.loop and ret then
      -- a return inside a loop: its value there
      ret.kept = ret.kept or {}
      if P.marked[ret] == nil then P.marked[ret] = {} end
      if not P.marked[ret][key] then
        P.marked[ret][key] = true
        edit({ k = "before", from = ret.stmt.s, to = ret.stmt.s, text = "__pe:keep(" .. lq(key) .. ", " .. v.var.name .. ");" })
      end
    end
    return key
  end

  local function late_error(v)
    raise("'" .. v.var.name .. "' is computed after a return that depends on state, so a page that starts with that "
      .. "return doesn't have it. Compute it above the `if` that returns", v.at or v.pos)
  end

  -- ---------------------------------------------------------------------------------------------------------------
  -- Expressions only the server computes

  -- The server's code for a value, over the values kept so far: it runs when the island is wrapped, or not at all
  local function lua_static(v)
    if v.t == "lit" then return v.none and "nil" or code_text(v.node) end
    if v.t == "static" then
      if v.loop then return nil end
      if not v.late then return "__pe.kept[" .. lq(static_key(v)) .. "]" end
      if v.expr then
        local id = leaf_of(v.expr.node, v.expr)
        return id and "__pe:leaf(" .. id .. ")"
      end
      return v.tree and lua_static(v.tree)
    end
    if v.t == "handler" and not v.late then
      if not P.kept_fns[v] then
        P.kept_fns[v] = "fn " .. v.stmt.name .. " " .. v.stmt.s
        edit({ k = "after", from = v.stmt.e, to = v.stmt.e, text = "__pe:keep(" .. lq(P.kept_fns[v]) .. ", " .. v.stmt.name .. ");" })
      end
      return "__pe.kept[" .. lq(P.kept_fns[v]) .. "]"
    end
    if v.t == "expr" and not A.dep(v) and #v.node.sink.jsx == 0 then
      local id = leaf_of(v.node, v)
      return id and "__pe:leaf(" .. id .. ")"
    end
    if v.t == "cond" and not v.cond.dep then
      local id, a, b = leaf_of(v.cond, v), lua_static(v.a), lua_static(v.b)
      return id and a and b and "(function() if __pe:leaf(" .. id .. ") then return " .. a .. " end return " .. b .. " end)()"
    end
    return nil
  end

  -- The text of an expression (a part of text: the body, or the code of a {...}) with its variables kept ones
  lua_text = function(node, sink, scope, vals, text)
    text = text or body
    local out, at = {}, node.s
    local reads = {}
    for _, r in ipairs(sink.reads) do if r.s >= node.s and r.s <= node.e and scope[r.name] then reads[#reads + 1] = r end end
    table.sort(reads, function(a, b) return a.s < b.s end)
    for _, r in ipairs(reads) do
      local v = vals[scope[r.name]]
      local lua = v and lua_static(v)
      if not lua then return nil end
      out[#out + 1] = text:sub(at, r.s - 1) .. lua
      at = r.s + #r.name
    end
    out[#out + 1] = text:sub(at, node.e)
    return one_line(table.concat(out))
  end

  -- The id of an expression the server computes once: where the body gets to it, or else for the browser
  leaf_of = function(node, site, sink, text)
    if P.leaf_ids[node] ~= nil then return P.leaf_ids[node] end
    P.leaf_ids[node] = false -- (reads itself: no)
    local lua = lua_text(node, sink or node.sink, site.scope, site.vals, text)
    if lua then
      local id = #P.leaves + 1
      P.leaves[id] = lua
      P.leaf_ids[node] = id
      if not text then around(node, "__pe:when(" .. id .. ", ", ")") end
      return id
    end
    return false
  end

  -- Whether the server can compute an expression of markup the browser renders: nothing in it changes there
  local function server_side(node, site, locals, sink)
    sink = sink or node.sink
    if node.lit or node.fn or node.name or #sink.writes > 0 then return false end
    for _, ref in ipairs(sink.jsx) do if ref.s >= node.s and ref.s <= node.e then return false end end
    for _, r in ipairs(sink.reads) do
      if locals and locals[r.name] and r.s >= node.s and r.s <= node.e then return false end
    end
    return not A.expr_dep(node, sink, site.scope, site.vals)
  end

  -- ---------------------------------------------------------------------------------------------------------------
  -- Values in the browser's code

  local function count_value(pos)
    P.values = P.values + 1
    if P.values > MAX_VALUES then
      raise("The conditions here multiply into too much browser code. Compute part of it in a local function, or split "
        .. "the component", pos or 1)
    end
  end

  -- The list for what a function reads: it may run later, when the state is another one than what its place in the
  -- page depends on
  local function later(env)
    local need = {}
    env.need[#env.need + 1] = { l = need }
    return need
  end

  -- A JS expression for a local function
  local function handler_js(v, env)
    local busy = P.in_progress[v]
    if busy then
      busy.recursive = true
      return busy.name
    end
    busy = { name = "__fn" .. v.stmt.s }
    P.in_progress[v] = busy
    local henv = make_env({ scope = v.scope, vals = env.site.vals, ret = env.site.ret }, later(env), { in_handler = true, strict = true })
    local js, async = LuaToJs.transpile_expr(v.stmt.prefix .. code_text(v.fn), henv, body_line(v.fn.s))
    P.in_progress[v] = nil
    async = async or js:sub(1, 6) == "async "
    if busy.recursive then js = "(()=>{const " .. busy.name .. "=" .. js .. ";return " .. busy.name .. "})()" end
    return js, async
  end

  -- A place that shows a value of the server's which may be markup: entry is its name or its expression's id. Each
  -- place is a site; the returns of the component, of which one is shown at a time, share the parts (the elements).
  local function new_slot(entry)
    P.n_slots = P.n_slots + 1
    local counts = P.return_parts or P.parts
    local n = (counts[entry] or 0) + 1
    counts[entry] = n
    return { site = P.n_slots, part = (P.return_parts and "r" or "b") .. n .. "." .. entry }
  end

  local function slot_call(slot, need, entry)
    need[#need + 1] = { h = entry, part = slot.part }
    return "__pe.php.lua_slot(p," .. json.encode(type(entry) == "number" and "$" .. entry or entry) .. ","
      .. slot.site .. "," .. json.encode(slot.part) .. ")"
  end

  local function slot_js(need, entry) return slot_call(new_slot(entry), need, entry) end

  local function static_js(v, env)
    if v.loop then
      if not env.site.ret then
        raise("'" .. v.var.name .. "' is a value of this loop's, which the browser doesn't have. Keep the rows in a table, "
          .. "and make the markup from them in the markup: {table_map(rows, function(row) return ... end)}", v.pos)
      end
    elseif v.late then
      if v.expr then
        local id = leaf_of(v.expr.node, v.expr)
        if not id then late_error(v) end
        if env.child then return slot_js(env.need, id) end
        env.need[#env.need + 1] = id
        return "p.$" .. id
      elseif v.tree then
        return value_js(v.tree, env)
      end
      late_error(v)
    end
    local key = static_key(v, env.site.ret)
    if env.child and (env.strict or v.var.name == "children") then return slot_js(env.need, key) end
    env.need[#env.need + 1] = key
    return "p." .. key
  end

  -- What the expressions of a statement the browser runs read, without the and/or that read what it changes
  local function loop_sink(v)
    local sink = { reads = {}, writes = {}, jsx = {}, groups = {} }
    local inside, groups = {}, {}
    for _, var in ipairs(v.vars) do inside[var.name] = true end
    local function add(from)
      if not from then return end
      for _, r in ipairs(from.reads) do sink.reads[#sink.reads + 1] = r end
      for _, r in ipairs(from.jsx) do sink.jsx[#sink.jsx + 1] = r end
      for _, g in ipairs(from.groups or {}) do groups[#groups + 1] = g end
    end
    local function walk(stmt)
      for _, var in ipairs(type((stmt.vars or {})[1]) == "table" and stmt.vars or {}) do inside[var.name] = true end
      for _, var in ipairs(stmt.var_list or {}) do inside[var.name] = true end
      if stmt.var then inside[stmt.var.name] = true end
      for _, list in ipairs({ stmt.exprs or {}, stmt.head or {} }) do
        for _, e in ipairs(list) do add(e.sink) end
      end
      for _, e in ipairs({ stmt.tail or false, stmt.expr or false, stmt.fn or false }) do if e then add(e.sink) end end
      add(stmt.lhs)
      for _, b in ipairs(stmt.branches or {}) do
        if b.cond then add(b.cond.sink) end
        for _, s in ipairs(b.body) do walk(s) end
      end
      if type(stmt.body) == "table" then for _, s in ipairs(stmt.body) do walk(s) end end
    end
    walk(v.stmt)
    for _, g in ipairs(groups) do
      local own = false
      for _, r in ipairs(sink.reads) do own = own or (inside[r.name] and r.s >= g.s and r.s <= g.e) end
      if not own then sink.groups[#sink.groups + 1] = g end
    end
    return sink
  end

  -- `var` after a statement the browser runs (a loop, t.k = v), from what its variables were before
  local function code_js(v, env)
    local names, args, locals = {}, {}, {}
    local async = false
    for _, var in ipairs(v.vars) do
      local before = v.before[var]
      local js, a = "null", nil
      if before then
        if (before.t == "static" or before.t == "expr") and (before.expr or before).node and (before.expr or before).node.tbl then
          before = before.expr and before or { expr = before }
          -- (a table the body fills: a new one each time)
          js, a = LuaToJs.transpile_expr(code_text(before.expr.node),
            make_env(before.expr, env.need, { strict = true, in_handler = env.in_handler }), body_line(before.expr.node.s))
        else
          js, a = value_js(before, env)
        end
      end
      async = async or a
      local name = "_v_" .. var.name
      names[#names + 1], args[#args + 1] = name, js
      locals[var.name] = name
    end
    local sink = loop_sink(v)
    if env.in_handler then
      -- (a handler waits for the server before the loop, for the values the loop only reads)
      for _, r in ipairs(sink.reads) do
        local val = not locals[r.name] and v.scope[r.name] and v.before[v.scope[r.name]]
        if val and (val.t == "expr" or val.t == "cond" or val.t == "code") and A.dep(val) then
          local js, a = value_js(val, env)
          if a then
            async = true
            local name = "_v_" .. r.name
            names[#names + 1], args[#args + 1] = name, js
            locals[r.name] = name
          end
        end
      end
    end
    local eenv = make_env({ scope = v.scope, vals = v.before }, env.need, { strict = true, locals = locals, in_handler = env.in_handler })
    local code, cenv = split_groups(v.stmt, sink, { scope = v.scope, vals = v.before }, eenv, body, nil, true)
    local js, a = LuaToJs.transpile_expr("function() " .. code .. " return " .. v.var.name .. " end", cenv, body_line(v.stmt.s))
    if a or js:sub(1, 6) == "async " then
      raise("'" .. v.var.name .. "' is computed with a server function in a loop that depends on state. Let a server "
        .. "function return the finished value", v.stmt.s)
    end
    return "((" .. table.concat(names, ",") .. ")=>(" .. js .. ")())(" .. table.concat(args, ",") .. ")", async
  end

  -- What a table the browser changes was before must be one it made itself, or it would change the server's
  -- (or state's) table again at each update
  local function check_fresh(v, var, at)
    local before = v.before[var]
    if not before then return end
    if before.t == "code" and before.var == var then return end
    if before.t == "lit" then return end
    if (before.t == "static" and before.expr and before.expr.node.tbl) or (before.t == "expr" and before.node.tbl) then return end
    raise("'" .. var.name .. "' is changed in place here, depending on state, and it isn't a table made in the body. Start "
      .. "from a new table (local " .. var.name .. " = {}), or use table_map, table_filter or table_merge", at)
  end

  local function in_place_targets(stmt, out)
    if stmt.k == "assign" then
      for _, t in ipairs(stmt.targets) do if not t.simple then out[stmt.scope[t.name] or 0] = true end end
    elseif stmt.k == "call" and stmt.expr.args and stmt.expr.args[1] and stmt.expr.args[1].name then
      if ({ ["table.insert"] = true, ["table.remove"] = true, ["table.sort"] = true })[stmt.expr.callee or ""] then
        out[stmt.scope[stmt.expr.args[1].name] or 0] = true
      end
    end
    for _, b in ipairs(stmt.branches or {}) do for _, s in ipairs(b.body) do in_place_targets(s, out) end end
    if type(stmt.body) == "table" then for _, s in ipairs(stmt.body) do in_place_targets(s, out) end end
    return out
  end

  -- A condition inside a loop the browser runs is the browser's: what only the server may decide belongs outside
  local function check_loop_conditions(v)
    if v.stmt.k ~= "loop" then return end
    local inside, guarded, open = {}, {}, {}
    local function note(stmt)
      for _, var in ipairs(stmt.vars and type(stmt.vars[1]) == "table" and stmt.vars or {}) do inside[var] = true end
      for _, var in ipairs(stmt.var_list or {}) do inside[var] = true end
      if stmt.var then inside[stmt.var] = true end
      for _, b in ipairs(stmt.branches or {}) do for _, s in ipairs(b.body) do note(s) end end
      if type(stmt.body) == "table" then for _, s in ipairs(stmt.body) do note(s) end end
    end
    note(v.stmt)
    for _, var in ipairs(v.vars) do inside[var] = true end
    local function reads(sink, scope, guard)
      for _, r in ipairs(sink.reads) do
        local var = scope[r.name]
        local val = var and not inside[var] and v.before[var]
        if val and val.t == "static" then
          if guard then guarded[var] = guarded[var] or guard else open[var] = true end
        end
      end
    end
    local function walk(stmt, guard)
      for _, e in ipairs(stmt.exprs or {}) do reads(e.sink, stmt.scope, guard) end
      for _, e in ipairs(stmt.head or {}) do reads(e.sink, stmt.scope, guard) end
      if stmt.tail then reads(stmt.tail.sink, stmt.inner, guard) end
      if stmt.lhs then reads(stmt.lhs, stmt.scope, guard) end
      if stmt.expr then reads(stmt.expr.sink, stmt.scope, guard) end
      if stmt.fn then reads(stmt.fn.sink, stmt.inner, guard) end
      for _, b in ipairs(stmt.branches or {}) do
        local g = guard
        if b.cond then
          reads(b.cond.sink, stmt.scope, guard)
          local own, outside = false, false
          for _, r in ipairs(b.cond.sink.reads) do
            local var = stmt.scope[r.name]
            if var and inside[var] then own = true end
            if var and not inside[var] and v.before[var] and not A.dep(v.before[var]) then outside = true end
          end
          if outside and not own then g = g or b.cond end
        end
        for _, s in ipairs(b.body) do walk(s, g) end
      end
      if type(stmt.body) == "table" then for _, s in ipairs(stmt.body) do walk(s, guard) end end
    end
    walk(v.stmt)
    for var, cond in pairs(guarded) do
      if not open[var] then
        raise("The browser runs this loop, so it would get '" .. var.name .. "' whatever `" .. code_text(cond) .. "` is. Decide it "
          .. "before the loop: local shown = " .. code_text(cond) .. " and " .. var.name .. " or nil", cond.s)
      end
    end
  end

  -- A value as a JS expression. env says where it is read from: env.need collects what the server has to send for it.
  value_js = function(v, env)
    count_value(v.pos)
    if v.t == "state" then return "s." .. v.var.name end
    if v.t == "static" then return static_js(v, env) end
    if v.t == "unset" then return "null" end
    if v.t == "lit" then
      if v.none then return "null" end
      return (LuaToJs.transpile_expr(code_text(v.node), env, body_line(v.node.s)))
    end
    if v.t == "handler" then return handler_js(v, env) end
    if v.t == "run" then return "((...__a)=>s.__call(" .. v.idx .. ",...__a))" end
    if v.t == "code" then
      local targets = in_place_targets(v.stmt, {})
      for _, var in ipairs(v.vars) do if targets[var] then check_fresh(v, var, v.stmt.s) end end
      check_loop_conditions(v)
      return code_js(v, env)
    end
    if v.t == "cond" then
      local tree = {}
      local c, async
      c, tree.c, async = cond_js(v.cond, v.cond.sink, v, env)
      env.need[#env.need + 1] = tree
      local function reached(list, need)
        local known = #need > 0 and reach_need(list)
        return known and { { g = known, a = need, b = {} } } or need
      end
      local a_need, b_need = {}, {}
      local ajs, a_async = value_js(v.a, env.with(a_need))
      local bjs, b_async = value_js(v.b, env.with(b_need))
      tree.a, tree.b = reached(v.reach_a, a_need), reached(v.reach_b, b_need)
      return "(" .. c .. "?" .. ajs .. ":" .. bjs .. ")", async or a_async or b_async
    end
    if v.t == "expr" then
      local node = v.node
      if server_side(node, v) then
        local id = leaf_of(node, v)
        if id then
          if env.child then return slot_js(env.need, id) end
          env.need[#env.need + 1] = id
          return "p.$" .. id
        end
      end
      local o = { in_handler = env.in_handler, strict = true, child = env.child and node.name ~= nil }
      local js, async = expression_js(node, node.sink, make_env({ scope = v.scope, vals = v.vals }, env.need, o), nil, body_line(node.s))
      return "(" .. js .. ")", async
    end
    raise(v.msg and ("'" .. env.reading .. "' " .. v.msg) or "The browser can't follow this value", v.pos)
  end

  -- Whether the server's answers are part of a condition's need, so that it may already be decided on the server
  local function server_part(need)
    if need.n or need.k ~= nil then return true end
    if need["not"] then return server_part(need["not"]) end
    if need.ra or need.rb then return true end
    for _, part in ipairs(need["and"] or need["or"] or need.q or {}) do if server_part(part) then return true end end
    return false
  end

  -- Whether a condition's need says anything of it: the server's answer, or which atom of the state it is
  local function informative(need)
    if need.x or need.n or need.k ~= nil or need.ra or need.rb then return true end
    if need["not"] then return informative(need["not"]) end
    for _, part in ipairs(need["and"] or need["or"] or need.q or {}) do if informative(part) then return true end end
    return false
  end

  -- A condition that may be decided on the server although its JS would start with what the state decides: the server
  -- sends its answer, and the JS runs only without one
  local function answered(js, need)
    P.conds = P.conds + 1
    need.id = P.conds
    return "(p.$c" .. need.id .. "??" .. js .. ")", need
  end

  -- The value the plain name `node` has at `site`, if it depends on state
  local function named_value(node, site, locals)
    local var = node.name and not (locals and locals[node.name]) and site.scope[node.name]
    local v = var and site.vals[var]
    return v and (v.t == "expr" or v.t == "cond") and A.dep(v) and v or nil
  end

  -- The id of a value of the server's that a condition only asks whether it is true
  local function static_leaf(v)
    if P.leaf_ids[v] == nil then
      local lua = lua_static(v)
      P.leaf_ids[v] = false
      if lua then
        P.leaves[#P.leaves + 1] = lua
        P.leaf_ids[v] = #P.leaves
      end
    end
    return P.leaf_ids[v]
  end

  local function lit_truth(node, text)
    local code = code_text(node, text):gsub("[()%s]", "")
    return code ~= "nil" and code ~= "false"
  end

  local function constant_truth(v) return v.t == "lit" and not v.none and lit_truth(v.node) end

  local function negated(js, need, async)
    if need.k ~= nil then return tostring(not need.k), { k = not need.k } end
    return "!" .. js, { ["not"] = need }, async
  end

  -- c ? a : b as a condition; ra, rb: see M:decide in lyn.runtime.component_context
  local function choice(env, c, cneed, a, aneed, b, bneed, ra, rb)
    if aneed.k ~= nil and bneed.k ~= nil and (aneed.k == bneed.k or not (ra or rb)) then
      if aneed.k == bneed.k then return a, aneed end
      if aneed.k then return c, cneed end
      return negated(c, cneed)
    end
    local js, need = "(" .. c .. "?" .. a .. ":" .. b .. ")", { q = { cneed, aneed, bneed }, ra = ra, rb = rb }
    if not env.dry and server_part(need) then js, need = answered(js, need) end
    return js, need
  end

  -- The env to read a value's own code in, as a condition. A dry one is only asked what the server knows: no JS is
  -- made, and what depends on state is { d = {} }.
  local function value_env(v, env)
    if env.dry then return { dry = true, through = true } end
    local sub = make_env({ scope = v.scope, vals = v.vals }, {}, { in_handler = env.in_handler, strict = true })
    sub.through = true
    return sub
  end

  -- Whether an expression reads a local of a function around it, or holds markup: the server can't decide it
  local function foreign(node, sink, locals)
    for _, r in ipairs(sink.reads) do
      if locals and locals[r.name] and r.s >= node.s and r.s <= node.e then return true end
    end
    for _, ref in ipairs(sink.jsx) do if ref.s >= node.s and ref.s <= node.e then return true end end
    return false
  end

  -- Its need names what it asks of the state (x: an atom), so that the server knows when two conditions are the same:
  -- their JS is, and nothing in it can give another answer the second time. e: whether it equals that literal.
  local IMPURE = { "random", "os_time", "%.time%(", "serverValue", "callServer", "await", "__call", "Date", "document", "window%." }
  local function bare(js) -- without the parentheses around all of it
    while js:sub(1, 1) == "(" do
      local depth, i = 0, 1
      while i <= #js do
        local c = js:sub(i, i)
        if c == '"' then
          repeat i = i + (js:sub(i, i) == "\\" and 2 or 1) until i > #js or js:sub(i, i) == '"'
        elseif c == "(" then depth = depth + 1
        elseif c == ")" then
          depth = depth - 1
          if depth == 0 then break end
        end
        i = i + 1
      end
      if i ~= #js then return js end
      js = js:sub(2, -2)
    end
    return js
  end
  local function atom(js)
    if not js then return nil end
    js = bare(js)
    for _, word in ipairs(IMPURE) do if js:find(word) then return nil end end
    if not P.atoms[js] then
      P.n_atoms = P.n_atoms + 1
      P.atoms[js] = P.n_atoms
    end
    return P.atoms[js]
  end

  -- The JS of something for its atom only. What can't be compiled is reported where its code is needed.
  local function dry_js(key, vals, compile)
    local known = P.dry[key]
    if known and known.vals == vals then return known.js end
    local busy, calls, values = {}, {}, P.values
    for k, v in pairs(P.in_progress) do busy[k] = v end
    for k, v in pairs(C.server_functions) do calls[k] = v end
    local ok, js = pcall(compile)
    P.in_progress, P.values = busy, values
    for k in pairs(C.server_functions) do if calls[k] == nil then C.server_functions[k] = nil end end
    P.dry[key] = { vals = vals, js = ok and js or nil }
    return P.dry[key].js
  end

  -- A value whose JS the browser has to run: js, its need, async
  local function opaque_value(v, env, equals)
    if env.dry then
      local js = dry_js(v, v.vals, function()
        return value_js(v, make_env({ scope = v.scope or {}, vals = v.vals or {} }, {}, { in_handler = false, strict = true }))
      end)
      return "", { d = {}, x = atom(js), e = equals }
    end
    local need = {}
    local sub = make_env(env.site or { scope = v.scope or {}, vals = v.vals or {} }, need, { in_handler = env.in_handler, strict = true })
    sub.reading = env.reading
    local js, async = value_js(v, sub)
    return js, { d = need, x = atom(js), e = equals }, async
  end

  local function opaque_code(node, sink, site, env, text, equals)
    local alone = not foreign(node, sink, env.locals)
    local function compile(part, to)
      local code, cenv = split_groups(part, sink, site, to, text)
      return LuaToJs.transpile_expr(code, cenv, not text and body_line(part.s) or nil)
    end
    local function dry(part)
      return alone and dry_js(part, site.vals, function()
        return compile(part, make_env(site, {}, { in_handler = false, strict = true }))
      end)
    end
    -- a ~= b is "not" of the atom a == b
    local function ask(need, js)
      local right = js and node.differs and dry(node.differs)
      js = js and bare(js)
      local op, from = nil, right and #js - #right + 1
      if right and js:sub(from) == right then op = js:sub(1, from - 1):match("!==?$") end
      if not op then return { d = need, x = atom(js), e = equals } end
      js = js:sub(1, from - 1 - #op) .. "=" .. op:sub(2) .. js:sub(from)
      return { ["not"] = { d = need, x = atom(js) } }
    end
    if env.dry then return "", ask({}, dry(node)) end
    local need = {}
    local js, async = compile(node, make_env(site, need, { in_handler = env.in_handler, strict = true }))
    return js, ask(need, alone and js), async
  end

  -- x == lit for a value or an expression x that the server knows, as a leaf of its own
  local function equals_leaf(x, lit, lua)
    local ids = P.equal_ids[x] or {}
    P.equal_ids[x] = ids
    if ids[lit] == nil then
      ids[lit] = false
      lua = lua()
      if lua then
        P.leaves[#P.leaves + 1] = "(" .. lua .. ") == " .. lit
        ids[lit] = #P.leaves
      end
    end
    return ids[lit]
  end

  -- Whether an expression is something else than true, false or nil for sure
  local function solid(node) return node.solid or node.tbl or node.fn or node.jsx or false end

  -- Whether a value, or an expression, is true or false for sure (not nil, not anything else)
  local is_bool
  local function value_is_bool(v)
    if v.t == "lit" then
      local code = not v.none and code_text(v.node):gsub("[()%s]", "")
      return code == "true" or code == "false"
    end
    if P.bools[v] == nil then
      P.bools[v] = false
      if v.t == "cond" then P.bools[v] = value_is_bool(v.a) and value_is_bool(v.b)
      elseif v.t == "expr" then P.bools[v] = is_bool(v.node, v)
      elseif v.t == "static" and v.expr then P.bools[v] = is_bool(v.expr.node, v.expr)
      elseif v.t == "static" and v.tree then P.bools[v] = value_is_bool(v.tree) end
    end
    return P.bools[v]
  end
  is_bool = function(node, site, locals, text)
    if node.bool or node.op == "not" then return true end
    if node.op == "and" or node.op == "or" then return is_bool(node.a, site, locals, text) and is_bool(node.b, site, locals, text) end
    if node.lit then
      local code = code_text(node, text):gsub("[()%s]", "")
      return code == "true" or code == "false"
    end
    local var = node.name and not (locals and locals[node.name]) and site.scope[node.name]
    local v = var and site.vals[var]
    return v ~= nil and v ~= false and value_is_bool(v)
  end

  local function is_literal(lit, js, need, async)
    return "((" .. js .. ")" .. (lit == "nil" and "==null" or "===" .. lit) .. ")", need, async
  end

  -- x == lit (true, false or nil) as a condition, for an expression and for a value. A flag is followed to the
  -- constants and comparisons it was made from; x == false is "not x" only where x is true or false for sure.
  local value_equals
  local function equals(node, sink, site, env, text, lit)
    if node.lit then
      local yes = code_text(node, text):gsub("[()%s]", "") == lit
      return tostring(yes), { k = yes }
    end
    if solid(node) then return "false", { k = false } end
    if not A.expr_dep(node, sink, site.scope, site.vals) and not foreign(node, sink, env.locals) then
      local id = equals_leaf(node, lit, function() return lua_text(node, sink, site.scope, site.vals, text) end)
      if id then return "p.$b" .. id, { n = id } end
    end
    if is_bool(node, site, env.locals, text) then
      if lit == "nil" then return "false", { k = false } end
      local js, need, async = cond_js(node, sink, site, env, text)
      if lit == "false" then return negated(js, need, async) end
      return js, need, async
    end
    local held = named_value(node, site, env.locals)
    if held then
      env.reading = node.name
      return value_equals(held, env, lit)
    elseif node.op == "and" or node.op == "or" then
      -- a and b: b when a is true, else a, which is false or nil; a or b: the other way round
      local c, cneed, async = cond_js(node.a, sink, site, env, text)
      local is_and = node.op == "and"
      local function left() -- (what the left side is once it is known to be true, or not)
        local sure = is_bool(node.a, site, env.locals, text)
        local never = lit == (is_and and "true" or "false") or (lit == "nil" and (sure or not is_and))
        if never then return "false", { k = false } end
        if sure then return "true", { k = true } end
        return equals(node.a, sink, site, env, text, lit)
      end
      local a, aneed, a_async, b, bneed, b_async
      if is_and then
        a, aneed, a_async = equals(node.b, sink, site, env, text, lit)
        b, bneed, b_async = left()
      else
        a, aneed, a_async = left()
        b, bneed, b_async = equals(node.b, sink, site, env, text, lit)
      end
      local js, need = choice(env, c, cneed, a, aneed, b, bneed)
      return js, need, async or a_async or b_async
    end
    return is_literal(lit, opaque_code(node, sink, site, env, text, lit))
  end

  value_equals = function(v, env, lit)
    if not env.dry then count_value(v.pos) end
    if v.t == "unset" or (v.t == "lit" and v.none) then
      return tostring(lit == "nil"), { k = lit == "nil" }
    elseif v.t == "lit" then
      local yes = code_text(v.node):gsub("[()%s]", "") == lit
      return tostring(yes), { k = yes }
    elseif v.t == "static" then
      local id = equals_leaf(v, lit, function() return lua_static(v) end)
      if id then return "p.$b" .. id, { n = id } end
    elseif v.t == "expr" and (#v.node.sink.jsx == 0 or solid(v.node)) then
      return equals(v.node, v.node.sink, v, value_env(v, env), nil, lit)
    elseif v.t == "cond" then
      local c, cneed, async = cond_js(v.cond, v.cond.sink, v, value_env(v, env))
      local a, aneed, a_async = value_equals(v.a, env, lit)
      local b, bneed, b_async = value_equals(v.b, env, lit)
      local js, need = choice(env, c, cneed, a, aneed, b, bneed, reach_need(v.reach_a), reach_need(v.reach_b))
      return js, need, async or a_async or b_async
    end
    return is_literal(lit, opaque_value(v, env, lit))
  end

  -- A local's value as a condition: what it was computed from counts, as if it were written in the condition
  local function value_cond(v, env)
    if not env.dry then count_value(v.pos) end
    if v.t == "unset" or v.t == "lit" then
      local yes = constant_truth(v)
      return tostring(yes), { k = yes }
    elseif v.t == "static" then
      local id = static_leaf(v)
      if id then return "p.$b" .. id, { n = id } end
    elseif v.t == "expr" and (#v.node.sink.jsx == 0 or solid(v.node)) then
      return cond_js(v.node, v.node.sink, v, value_env(v, env))
    elseif v.t == "cond" then
      local c, cneed, async = cond_js(v.cond, v.cond.sink, v, value_env(v, env))
      local a, aneed, a_async = value_cond(v.a, env)
      local b, bneed, b_async = value_cond(v.b, env)
      local js, need = choice(env, c, cneed, a, aneed, b, bneed, reach_need(v.reach_a), reach_need(v.reach_b))
      return js, need, async or a_async or b_async
    end
    local js, need, async = opaque_value(v, env)
    return "__pe.php.lua_bool(" .. js .. ")", need, async
  end

  -- A condition: JS that is true or false, and its need. Operands that read no state are the server's: they come
  -- first, so that what the server ruled out is never computed. A local is seen through to what it was computed from.
  cond_js = function(node, sink, site, env, text)
    if node.lit then
      local yes = lit_truth(node, text)
      return tostring(yes), { k = yes }
    end
    if solid(node) then return "true", { k = true } end
    local dep = A.expr_dep(node, sink, site.scope, site.vals)
    if not dep and not foreign(node, sink, env.locals) then
      local id = leaf_of(node, site, sink, text)
      if id then return "p.$b" .. id, { n = id } end
      if not env.through then
        raise("The server has to decide `" .. code_text(node, text) .. "`, and it reads something that isn't known before the "
          .. "`if` that depends on state. Compute it in a local at the top of the component", node.s)
      end
    end
    local held = named_value(node, site, env.locals)
    if held then
      env.reading = node.name
      return value_cond(held, env)
    end
    if node.op == "not" then
      return negated(cond_js(node.a, sink, site, env, text))
    elseif node.cmp then
      local js, need, async = equals(node.cmp.x, sink, site, env, text, node.cmp.lit)
      if node.cmp.neg then return negated(js, need, async) end
      return js, need, async
    elseif node.op == "and" or node.op == "or" then
      local parts = {}
      local function flat(n)
        if n.op == node.op then flat(n.a); flat(n.b) else parts[#parts + 1] = n end
      end
      flat(node)
      -- 1: what the server decides, 2: the rest, in the order it was written
      local js, need, async, late = { {}, {} }, { {}, {} }, false, false
      for _, n in ipairs(parts) do
        local pjs, pneed, pasync = cond_js(n, sink, site, env, text)
        local rank = (pneed.n or pneed.k ~= nil) and 1 or 2
        if rank == 2 and #js[2] > 0 and server_part(pneed) then late = true end
        table.insert(js[rank], pjs)
        table.insert(need[rank], pneed)
        async = async or pasync
      end
      local all, needs = {}, {}
      for r = 1, 2 do
        for k, x in ipairs(js[r]) do all[#all + 1], needs[#needs + 1] = x, need[r][k] end
      end
      local whole, tree = "(" .. table.concat(all, node.op == "and" and "&&" or "||") .. ")", { [node.op] = needs }
      if late and not env.dry then whole, tree = answered(whole, tree) end
      return whole, tree, async
    end
    local js, need, async = opaque_code(node, sink, site, env, text)
    return "__pe.php.lua_bool(" .. js .. ")", need, async
  end

  -- What the server knows of a value, or of an operand of and/or before its JS runs, as a condition for a need (see
  -- M:decide in lyn.runtime.component_context): nil when nothing is, because all of it depends on state
  local function known_value(v)
    if v.t == "truth" then return { k = v.yes } end
    if v.t == "all" then
      local parts, some = {}, false
      for i, x in ipairs(v.list) do
        local known = known_value(x)
        parts[i] = known or { d = {} }
        some = some or known ~= nil
      end
      return some and { ["and"] = parts } or nil
    end
    if v.t == "cond" then
      -- (its branches may be the constants above)
      local _, c = cond_js(v.cond, v.cond.sink, v, { dry = true, through = true })
      local need = { q = { c, known_value(v.a) or { d = {} }, known_value(v.b) or { d = {} } },
        ra = reach_need(v.reach_a), rb = reach_need(v.reach_b) }
      return informative(need) and need or nil
    end
    local _, need = value_cond(v, { dry = true, through = true })
    return informative(need) and need or nil
  end
  -- What it knows of whether a branch of an if got to its end, when it can return before that
  reach_need = function(list) return list and known_value({ t = "all", list = list }) or nil end
  local function known_part(node, sink, site, locals, text)
    local _, need = cond_js(node, sink, site, { dry = true, through = true, locals = locals }, text)
    return informative(need) and need or nil
  end

  -- env with another list of needs
  local function with_need(env, need, child, in_handler)
    local out = {}
    for k, v in pairs(env) do out[k] = v end
    if child == nil then child = env.child == true end
    if in_handler == nil then in_handler = env.in_handler end
    for k, v in pairs(env.with(need, child, in_handler)) do out[k] = v end
    out.locals, out.comp_depth, out.comp_stack, out.on_server_call = env.locals, env.comp_depth, env.comp_stack, env.on_server_call
    return out
  end

  -- An expression as JS. The right side of an and/or runs only when the left side lets it, so what it reads is sent
  -- only if the server's part of the left side does.
  expression_js = function(node, sink, env, text, line)
    if env.site and (node.bool or node.op == "not") and server_side(node, env.site, env.locals, sink) then
      -- (the browser needs only the answer)
      local id = leaf_of(node, env.site, sink, text)
      if id then
        env.need[#env.need + 1] = id
        return "p.$" .. id
      end
    elseif env.site and (node.cmp or node.op == "not") and not foreign(node, sink, env.locals)
      and known_part(node, sink, env.site, env.locals, text) then
      local js, need, async = cond_js(node, sink, env.site, env, text)
      env.need[#env.need + 1] = { c = need, a = {}, b = {} }
      return js, async
    end
    if env.site and (node.op == "and" or node.op == "or") then
      local ajs, a_async = expression_js(node.a, sink, env, text, line)
      local known = known_part(node.a, sink, env.site, env.locals, text)
      local need = env.need
      local right = env
      if known then
        need = {}
        right = with_need(env, need)
      end
      local bjs, b_async = expression_js(node.b, sink, right, text, line)
      if known and #need > 0 then
        env.need[#env.need + 1] = node.op == "and" and { g = known, a = need, b = {} } or { g = known, a = {}, b = need }
      end
      local js = LuaToJs.short_circuit(node.op, ajs, bjs, b_async)
      return js, a_async or b_async
    end
    local at = not text and body_line(node.s) or line and (line + count_newlines(text:sub(1, node.s - 1))) or nil
    local code, cenv = code_text(node, text), env
    if env.site then code, cenv = split_groups(node, sink, env.site, env, text, line) end
    return LuaToJs.transpile_expr(code, cenv, at)
  end

  -- The code of an expression with each and/or inside it ("Hi " .. (admin and name or "you") .. n) as a name of its
  -- own, and the env that knows those names: one that reads no state is the server's, and one that does sends
  -- only what its parts need (with server_only, that one stays as it is).
  split_groups = function(node, sink, site, env, text, line, server_only)
    local groups = {}
    for _, g in ipairs(sink.groups) do
      if g ~= node and g.s >= node.s and g.e <= node.e and not g.called then groups[#groups + 1] = g end
    end
    if #groups == 0 then return code_text(node, text), env end
    table.sort(groups, function(a, b) if a.s == b.s then return a.e > b.e end return a.s < b.s end)
    local out, known, at, n = {}, {}, node.s, 0
    for _, g in ipairs(groups) do
      if g.s >= at then
        local js, async
        local id = server_side(g, site, env.locals, sink) and leaf_of(g, site, sink, text)
        if id then
          env.need[#env.need + 1] = id
          js = "p.$" .. id
        elseif not server_only then
          js, async = expression_js(g, sink, env, text, line)
        end
        if js then
          n = n + 1
          local name = "__LYN_GROUP_" .. n .. "__"
          known[name] = { js, async }
          out[#out + 1] = (text or body):sub(at, g.s - 1) .. "(" .. name .. ")" .. ("\n"):rep(count_newlines(code_text(g, text)))
          at = g.e + 1
        end
      end
    end
    out[#out + 1] = (text or body):sub(at, node.e)
    local with = {}
    for k, v in pairs(env) do with[k] = v end
    with.lookup = function(name, e)
      local js = known[name]
      if js then return js[1], js[2] end
      return env.lookup(name, e)
    end
    return table.concat(out), with
  end

  -- The code of a {...} as JS
  local function code_js_of(expr, env, line)
    local node = Flow.code_node(expr)
    if not node then return LuaToJs.transpile_expr(expr.code, env, line) end
    return expression_js(node, node.sink, env, expr.code, line)
  end

  -- What lua_to_js asks about names: each one is the value it has at `site` ({ scope, vals })
  make_env = function(site, need, o)
    o = o or {}
    local env
    local function value(name)
      local var = site.scope[name]
      if not var or (o.closure and o.closure[name]) then return nil end
      return site.vals[var] or A.latest[var]
    end
    env = {
      site = site, need = need, strict = o.strict, child = o.child, in_handler = o.in_handler == true,
      locals = o.locals, closure = o.closure,
      jsx_nodes = jsx_nodes,
      emit_jsx = function(node, e) return emit_js(node, e) end,
      resolve_server_fn = C.resolve_server_fn,
      path = path, src = src,
      on_server_call = function(fqn) C.server_functions[fqn] = true end,
      on_nav = function() P.nav = true end,
      on_prop_read = function(name)
        if o.closure and o.closure[name] then return end
        -- a name of the file's, or a global
        if not P.free[name] then
          P.free[name] = true
          P.free[#P.free + 1] = { key = name, name = name }
        end
        need[#need + 1] = name
      end,
      lookup = function(name, e)
        local v = value(name)
        if not v then return nil end
        if v.t == "handler" then
          local h = env.local_handlers[name]
          return h.js_expr, h.is_async
        end
        local use = env
        if e and (e.child ~= env.child or e.in_handler ~= env.in_handler) then
          use = env.with(need, e.child == true, e.in_handler)
        end
        use.reading = name
        return value_js(v, use)
      end,
      is_var = function(name) return value(name) ~= nil end,
      states = setmetatable({}, { __index = function(_, name) local v = value(name) return v and v.t == "state" or nil end }),
      calls = setmetatable({}, { __index = function(_, name) local v = value(name) return v and v.t == "run" and v.idx or nil end }),
      props = setmetatable({}, { __index = function(_, name) local v = value(name) return v and v.t == "static" or nil end }),
      local_handlers = setmetatable({}, { __index = function(t, name)
        local v = value(name)
        if not (v and v.t == "handler") then return nil end
        local js, async = handler_js(v, env)
        local h = { js_expr = js, is_async = async }
        rawset(t, name, h)
        return h
      end }),
    }
    env.with = function(n, child, in_handler)
      if in_handler == nil then in_handler = env.in_handler end
      if child == nil then child = env.child end
      local e = make_env(site, n, { strict = env.strict, child = child, in_handler = in_handler, locals = env.locals, closure = env.closure })
      e.reading = env.reading
      return e
    end
    return env
  end

  -- ---------------------------------------------------------------------------------------------------------------
  -- Markup in the browser: __pe.h(...)

  local function sub_env(env, over)
    local out = {}
    for k, v in pairs(env) do out[k] = v end
    for k, v in pairs(over) do out[k] = v end
    return out
  end

  -- Whether an expression reads a local of a function around it (the row of table_map)
  local function reads_locals(node, locals)
    if not locals then return false end
    for _, r in ipairs(node.sink.reads) do if locals[r.name] then return true end end
    for _, ref in ipairs(node.sink.jsx) do
      local function element(el)
        for _, a in ipairs(el.attrs or {}) do
          local n = a.kind == "expr" and Flow.code_node(a.expr)
          if n and reads_locals(n, locals) then return true end
        end
        for _, c in ipairs(el.children or {}) do
          if c.kind == "element" and element(c) then return true end
          local n = c.kind == "expr" and Flow.code_node(c)
          if n and reads_locals(n, locals) then return true end
        end
        return false
      end
      if element(jsx_nodes[ref.id]) then return true end
    end
    return false
  end

  -- How markup the browser renders gets the value of a {...}: from the server ("leaf": computed there; "slot": a
  -- value of the body, which may be markup) or from its own code (nil)
  local function from_server(expr, site, strict, locals)
    local node = Flow.code_node(expr)
    if not node or not site then return nil end
    if node.name and not (locals and locals[node.name]) then
      local var = site.scope[node.name]
      local v = var and site.vals[var]
      if v and v.t == "static" and not v.loop and not v.late and (strict or node.name == "children") then
        return "slot", static_key(v)
      end
      return nil
    end
    if strict and server_side(node, site, locals) then
      local id = leaf_of(node, site, node.sink, expr.code)
      if id then return "leaf", id end
    end
    return nil
  end

  local function slot_of(c, entry)
    if not P.slots[c] then P.slots[c] = new_slot(entry) end
    return P.slots[c]
  end

  local function expr_js(expr, env, line)
    local kind, id = from_server(expr, env.strict and env.site, env.strict, env.locals)
    if kind == "leaf" then
      env.need[#env.need + 1] = id
      return "p.$" .. id
    end
    local node = Flow.code_node(expr)
    local over = { child = false, in_handler = env.in_handler or (node and node.fn) or false }
    return (code_js_of(expr, sub_env(env, over), line))
  end

  local function child_js(c, env)
    local kind, id = from_server(c, env.site, env.strict, env.locals)
    if kind then
      return slot_call(slot_of(c, id), env.need, id)
    end
    local node = Flow.code_node(c)
    return "__pe.php.lua_text(" .. code_js_of(c, sub_env(env, { child = node and node.name ~= nil }), line_at(c.offset)) .. ")"
  end

  local function children_js(list, env)
    local out = {}
    for _, c in ipairs(list) do
      if c.kind == "text" then out[#out + 1] = json.encode(c.value)
      elseif c.kind == "element" then out[#out + 1] = emit_js(c, env)
      elseif c.kind == "expr" then out[#out + 1] = child_js(c, env) end
    end
    return out
  end

  local function props_js(node, env)
    local out, perm, key = {}, nil, nil
    for _, a in ipairs(node.attrs) do
      local js
      if a.kind == "string" then js = json.encode(a.value)
      elseif a.kind == "bool" then js = "true"
      elseif a.kind == "expr" then
        local given = node.is_component and is_event_attr(a.name) and Flow.code_node(a.expr)
        local name = given and given.name
        if given and (given.fn or name and not env.props[name] and (env.local_handlers[name] or env.calls[name] ~= nil)) then
          -- A handler given to a component changes the state of who wrote it, when an element in the component calls it
          -- (which leaves that state in __s: see LuaToJs.transpile_handler; s here is only for reading)
          local h = LuaToJs.transpile_handler(a.expr.code, env.site and with_need(env, later(env), false, true) or sub_env(env, { child = false }), attr_line(a))
          js = "function(...__a){return(" .. h .. ")(this&&this.__s||s,p,...__a);}"
        elseif given and not name then
          -- A handler or none, such as {open and close or nil}: the component may ask which, so nil stays nil
          js = "((__h)=>{const __f=__h(s);return typeof __f==='function'?function(...__a){const __g=__h(this&&this.__s||s);"
            .. "return typeof __g==='function'?__g.apply(this,__a):undefined;}:__f;})((s)=>" .. expr_js(a.expr, env, attr_line(a)) .. ")"
        elseif a.name == "permission" or a.name == "key" or node.is_component then
          js = expr_js(a.expr, env, attr_line(a))
        elseif is_event_attr(a.name) then
          local n = Flow.code_node(a.expr)
          if env.strict and env.site and n and n.name and not (env.locals and env.locals[n.name]) and env.props[n.name] then
            raise_at("'" .. n.name .. "' is a handler of the component around " .. fn.name .. ", and this markup is rendered again in "
              .. "the browser, which can't attach it. Put the condition in the component that has the handler, or keep "
              .. "the element in the page and hide it: hidden={...}", a.offset)
          end
          js = LuaToJs.transpile_handler(a.expr.code, env.site and with_need(env, later(env), false, true) or sub_env(env, { child = false }), attr_line(a))
        else
          js = lua_attr_js(a.name, expr_js(a.expr, env, attr_line(a)))
        end
      end
      if a.name == "permission" then perm = js
      elseif a.name == "key" and node.is_component then key = js
      elseif js then out[#out + 1] = json.encode(a.name) .. ":" .. js end
    end
    return out, perm, key
  end

  -- Whether the server can render <node>, a component, for the browser: nothing in it changes there
  local function server_component(node, env)
    if not env.site or A.markup_live(node, env.site.scope, env.site.vals, env.locals) then return nil end
    local holder = { kind = "element", attrs = node.attrs, children = node.children }
    local live = false
    local function element(el)
      for _, a in ipairs(el.attrs or {}) do
        local n = a.kind == "expr" and Flow.code_node(a.expr)
        if n and reads_locals(n, env.locals) then live = true end
      end
      for _, c in ipairs(el.children or {}) do
        if c.kind == "element" then element(c) end
        local n = c.kind == "expr" and Flow.code_node(c)
        if n and reads_locals(n, env.locals) then live = true end
      end
    end
    element(holder)
    if live then return nil end
    if P.leaf_ids[node] == nil then
      P.leaf_ids[node] = false
      local ok = { true }
      local lua = emit_lua(node, { site = env.site, block = true, kept = ok })
      if ok[1] then
        P.leaves[#P.leaves + 1] = one_line(lua)
        P.leaf_ids[node] = #P.leaves
      end
    end
    return P.leaf_ids[node] or nil
  end

  local function inline_component(node, env)
    local cfn = C.local_components[node.tag]
    local depth = (env.comp_depth or 0) + 1
    local active = env.comp_stack or {}
    if not cfn or active[node.tag] or depth > 8 then return nil end
    -- Inlining would send the component's body to every visitor and skip its rules (H-48).
    if Analyzer.is_guarded(cfn.meta) then
      raise_at("<" .. node.tag .. "> has rules about who may use it ("
        .. table.concat(Analyzer.guard_names(cfn.meta), ", ") .. ") and can't be used in markup that changes "
        .. "in the browser: its content would be sent to everyone. Render it outside the reactive expression, "
        .. "or fetch its data from a guarded server function with callServer()", node.start_offset or cfn.start_offset)
    end
    local out, perm_js, key_js = props_js(node, env)
    if #node.children > 0 then
      out[#out + 1] = '"children":__pe.frag(' .. table.concat(children_js(node.children, env), ",") .. ")"
    end
    local c_props = { children = true }
    for _, p in ipairs(cfn.params or {}) do c_props[p.name] = true end
    local stack = { [node.tag] = true }
    for k, v in pairs(active) do stack[k] = v end
    local pref = "__cp" .. tostring(depth)
    local child_env = {
      states = {}, props = c_props, prop_ref = pref, derived = {}, calls = {}, local_handlers = {},
      jsx_nodes = jsx_nodes, emit_jsx = emit_js, resolve_server_fn = C.resolve_server_fn, in_handler = false,
      path = path, src = src, comp_depth = depth, comp_stack = stack, inlined = node.tag, strict = env.strict,
      on_server_call = env.on_server_call, on_nav = env.on_nav, need = {},
    }
    local js = LuaToJs.transpile_expr("function()\n" .. cfn.body .. "\nend", child_env, cfn.start_line)
    local call = "((" .. js:gsub("^%(%)=>", "(" .. pref .. ")=>", 1) .. ")({" .. table.concat(out, ",") .. "}))"
    if key_js then
      call = "((__kv=>{if(__kv&&typeof __kv==='object')__kv.key=" .. key_js .. ";return __kv;})(" .. call .. "))"
    end
    if perm_js then return "(__pe.php.is_allowed(" .. perm_js .. ")?" .. call .. ":null)" end
    return call
  end

  emit_js = function(node, env)
    if statement_markup[node] then A.flag(statement_markup[node]) end
    if node.is_fragment then return "__pe.frag([" .. table.concat(children_js(node.children, env), ",") .. "])" end
    if node.is_component then
      local cfn = C.local_components[node.tag]
      local slot
      if cfn and not C.is_stateful(cfn) then
        -- A component of this file runs in the browser too, unless only the server can (it calls a server function)
        -- and nothing in it changes
        local server_calls = {}
        local js = inline_component(node, sub_env(env, { on_server_call = function(fqn) server_calls[#server_calls + 1] = fqn end }))
        if js and (#server_calls == 0 or not env.strict) then
          for _, fqn in ipairs(server_calls) do env.on_server_call(fqn) end
          return js
        end
        slot = server_component(node, env)
        if js and not slot then
          for _, fqn in ipairs(server_calls) do env.on_server_call(fqn) end
          return js
        end
      elseif cfn or C.known_component(node.tag) ~= false then
        slot = server_component(node, env)
        if slot and not cfn and C.known_component(node.tag) == nil then slot = nil end -- (an editor: no other files)
        if not slot and (cfn or C.known_component(node.tag)) then
          raise_at("<" .. node.tag .. "> " .. (cfn and "has state of its own" or "is in another file") .. ", so the browser can't render it "
            .. "again, and this markup depends on state" .. (env.inlined and " (in <" .. env.inlined .. ">)" or "")
            .. (env.strict and ". Keep <" .. node.tag .. "> outside the condition, with what changes inside it: "
              .. "return <" .. node.tag .. ">{body}</" .. node.tag .. ">"
              or ". Write its markup here" .. (cfn and "" or ", or put the component in this file")), node.start_offset)
        end
      end
      if slot then
        return slot_call(slot_of(node, slot), env.need, slot)
      end
    end
    local out, perm_js = props_js(node, env)
    local args = { json.encode(node.tag), #out > 0 and ("{" .. table.concat(out, ",") .. "}") or "null" }
    for _, c in ipairs(children_js(node.children, env)) do args[#args + 1] = c end
    local call = "__pe.h(" .. table.concat(args, ",") .. ")"
    if perm_js then return "(__pe.php.is_allowed(" .. perm_js .. ")?" .. call .. ":null)" end
    return call
  end

  -- ---------------------------------------------------------------------------------------------------------------
  -- Markup on the server. ctx: { site, block = the browser renders it (no markers), strict = it is markup under a
  -- condition of the body, kept = for later: its variables are the kept ones, locals = of functions around it }

  local function merged(ctx, over)
    local out = {}
    for k, v in pairs(ctx) do out[k] = v end
    for k, v in pairs(over) do out[k] = v end
    return out
  end

  -- The code of a {...}, its markup rendered
  local function code_lua(expr, ctx)
    local node = Flow.code_node(expr)
    local code = expr.code or ""
    local line = line_at(expr.offset)
    if not node then
      return on_line(line, M.with_markup(code, jsx_nodes, src, function(id) return emit_lua(jsx_nodes[id], ctx) end))
    end
    local points = {}
    for _, ref in ipairs(node.sink.jsx) do
      local name = "__LYN_JSX_" .. ref.id .. "__"
      points[#points + 1] = { s = ref.s, e = ref.s + #name - 1, text = name }
    end
    if not ctx.kept then
      -- parts of an and/or the server computed for the browser too: once
      local function operands(n)
        local id = P.leaf_ids[n]
        if id then
          points[#points + 1] = { s = n.s, e = n.s - 1, text = "__pe:when(" .. id .. ", " }
          points[#points + 1] = { s = n.e + 1, e = n.e, text = ")" }
        elseif n.op == "and" or n.op == "or" then
          operands(n.a); operands(n.b)
        elseif n.op == "not" then
          operands(n.a)
        end
      end
      if node.op ~= "leaf" then operands(node) end
    end
    if ctx.kept then
      for _, r in ipairs(node.sink.reads) do
        local var = not (ctx.locals and ctx.locals[r.name]) and ctx.site.scope[r.name]
        if var then
          local v = ctx.site.vals[var]
          local lua = v and lua_static(v)
          if not lua then ctx.kept[1] = false end
          points[#points + 1] = { s = r.s, e = r.s + #r.name - 1, text = lua or "nil" }
        end
      end
    end
    local locals_of = {}
    for _, ref in ipairs(node.sink.jsx) do locals_of[ref.id] = Flow.merge_names(ctx.locals, ref.locals) end
    local function rendered(text)
      return M.with_markup(text, jsx_nodes, src, function(id) return emit_lua(jsx_nodes[id], merged(ctx, { locals = locals_of[id] })) end)
    end
    if #points == 0 then return on_line(line, code) end
    table.sort(points, function(a, b) return a.s < b.s end)
    local out, at = {}, 1
    for _, p in ipairs(points) do
      out[#out + 1] = code:sub(at, p.s - 1) .. p.text
      at = p.e + 1
    end
    out[#out + 1] = code:sub(at)
    return on_line(line, rendered(table.concat(out)))
  end

  local function env_at(ctx, need, o)
    o = o or {}
    o.closure = ctx.locals
    return make_env(o.final and { scope = ctx.site.scope, vals = ctx.site.final or ctx.site.vals, ret = ctx.site.ret } or ctx.site, need, o)
  end

  local function value_has_markup(v, seen)
    if not v or seen[v] then return false end
    seen[v] = true
    if v.t == "cond" then return value_has_markup(v.a, seen) or value_has_markup(v.b, seen) end
    local node, scope, vals = v.node, v.scope, v.vals
    if v.t == "handler" then node, vals = v.fn, A.final end
    if v.t == "code" then
      for _, m in ipairs(A.markup) do if m.stmt.s >= v.stmt.s and m.stmt.e <= v.stmt.e then return true end end
      return value_has_markup(v.before[v.var], seen)
    end
    if v.t ~= "expr" and v.t ~= "handler" then return false end
    if #node.sink.jsx > 0 then return true end
    for _, r in ipairs(node.sink.reads) do
      local var = scope[r.name]
      if var and value_has_markup(vals[var], seen) then return true end
      if r.name == "children" then return true end
    end
    return false
  end

  -- Whether a {...} may produce markup (elements, a list of them): a block, where a text can't show it
  local function is_block_expr(node, code, ctx)
    if code:find("__LYN_JSX_", 1, true) or code:find("table_map", 1, true) or code:find("array_map", 1, true) then return true end
    if code == "children" then return true end
    for _, r in ipairs(node and node.sink.reads or {}) do
      local var = not (ctx.locals and ctx.locals[r.name]) and ctx.site.scope[r.name]
      if var and value_has_markup(ctx.site.vals[var], {}) then return true end
    end
    return false
  end

  local function is_dep(expr, ctx)
    if not interactive or ctx.block then return false end
    local node = Flow.code_node(expr)
    if not node then return false end
    return A.expr_dep(node, node.sink, ctx.site.scope, ctx.site.vals, ctx.locals, true)
  end

  -- Whether markup made by a function (a row of table_map) has a handler, or a part that depends on state, which
  -- reads the function's locals. Only the browser's own copy of the list has those: the list is a block then, too.
  local function rows_live(sink, site, outer, seen)
    for _, ref in ipairs(sink.jsx) do
      local locals = Flow.merge_names(outer, ref.locals)
      local function code(expr, event)
        local n = Flow.code_node(expr)
        if not n then return false end
        if locals and (event or A.expr_dep(n, n.sink, site.scope, site.vals, locals, true)) and reads_locals(n, locals) then return true end
        return rows_live(n.sink, site, locals, seen)
      end
      local function element(el)
        for _, a in ipairs(el.attrs or {}) do if a.kind == "expr" and code(a.expr, is_event_attr(a.name)) then return true end end
        for _, c in ipairs(el.children or {}) do
          if (c.kind == "element" and element(c)) or (c.kind == "expr" and code(c, false)) then return true end
        end
        return false
      end
      if element(jsx_nodes[ref.id]) then return true end
    end
    for _, r in ipairs(sink.reads) do
      local var = not (outer and outer[r.name]) and site.scope[r.name]
      local v = var and site.vals[var]
      if v and v.t == "handler" and not seen[v] then
        seen[v] = true
        if rows_live(v.fn.sink, { scope = v.scope, vals = site.vals }, nil, seen) then return true end
      end
    end
    return false
  end

  local function is_live_list(c, ctx)
    if not interactive or ctx.block or ctx.locals then return false end
    local node = Flow.code_node(c)
    if not node then
      -- (`a : f(x)` reads as the method call a:f(x), so the ":" of `cond ? a : f(x)` is missing)
      raise_at("This can't be read as a Lua expression" .. ((c.code or ""):find("?", 1, true)
        and ": write `cond and a or b` in place of `cond ? a : b`" or ""), c.offset)
    end
    return rows_live(node.sink, ctx.site, nil, {})
  end

  -- Whether a child is a component of this file, without state, guards or server calls, with a prop that reads state
  local function follows_state(node, ctx)
    local cfn = node.is_component and not ctx.block and interactive and C.local_components[node.tag]
    if not cfn or C.is_stateful(cfn) or Analyzer.is_guarded(cfn.meta) then return false end
    for _, a in ipairs(node.attrs) do
      if a.kind == "expr" and not is_event_attr(a.name) and is_dep(a.expr, ctx) then return true end
    end
    return false
  end

  -- A child {...} that isn't a binding, in markup the browser renders: marked when it may be the server's markup
  local function slot_lua(c, ctx, code)
    if not ctx.block or ctx.kept then return nil end
    local kind, id = from_server(c, ctx.site, ctx.strict, ctx.locals)
    if not kind then return nil end
    if kind == "leaf" then
      local node = Flow.code_node(c)
      code = "__pe:when(" .. id .. ", " .. on_line(line_at(c.offset), code_text(node, c.code)) .. ")"
    end
    return "__pe:slot(" .. lq(slot_of(c, id).part) .. ", " .. code .. ")"
  end

  -- The server code of a child, as an item of __Html.element()'s children
  local function child_lua(c, ctx, of_component)
    if c.kind == "text" then return lq(c.value) end
    if c.kind == "element" then
      if follows_state(c, ctx) then
        -- A block of its own: the browser renders the component again when the state its props read changes
        local slot, need = P.n_block, {}
        P.n_block = slot + 1
        local js = emit_js(c, env_at(ctx, need))
        P.blocks[#P.blocks + 1] = { id = slot, js = "(s,p)=>{return " .. js .. ";}" }
        P.need.b[slot] = need
        return "__pe:block(" .. slot .. ", " .. emit_lua(c, merged(ctx, { block = true })) .. ")"
      end
      local lua = emit_lua(c, ctx)
      if ctx.block and not ctx.kept and c.is_component and P.leaf_ids[c] then
        lua = "__pe:slot(" .. lq(slot_of(c, P.leaf_ids[c]).part) .. ", __pe:when(" .. P.leaf_ids[c] .. ", " .. lua .. "))"
      end
      return lua
    end
    if c.kind ~= "expr" then return nil end
    local list = is_live_list(c, ctx)
    if list or is_dep(c, ctx) then
      local need = {}
      local env = env_at(ctx, need)
      local node = Flow.code_node(c)
      local function inner() return code_lua(c, merged(ctx, { block = true })) end
      if list or is_block_expr(node, c.code, ctx) then
        local slot = P.n_block; P.n_block = slot + 1
        local js = code_js_of(c, sub_env(env, { child = node.name ~= nil }), line_at(c.offset))
        P.blocks[#P.blocks + 1] = { id = slot, js = "(s,p)=>{return " .. js .. ";}" }
        P.need.b[slot] = need
        return "__pe:block(" .. slot .. ", " .. inner() .. ")"
      end
      local slot = P.n_text; P.n_text = slot + 1
      local js = code_js_of(c, env, line_at(c.offset))
      P.texts[#P.texts + 1] = { id = slot, js = "(s,p)=>{return __pe.php.lua_text(" .. js .. ");}" }
      P.need.t[slot] = need
      return "__pe:text(" .. slot .. ", " .. inner() .. ")"
    end
    local lua = code_lua(c, ctx)
    lua = slot_lua(c, ctx, lua) or lua
    return of_component and lua or ("__Html.raw(__Html.child(" .. lua .. "))")
  end

  local function children_lua(list, ctx, of_component)
    local out = {}
    for _, c in ipairs(list) do out[#out + 1] = child_lua(c, ctx, of_component) end
    return table.concat(out, ", ")
  end

  local function attr_lua(a, ctx)
    if a.kind == "bool" then return "true" end
    if a.kind == "string" then return lq(a.value) end
    if ctx.block and ctx.strict and not ctx.kept then
      local kind, id = from_server(a.expr, ctx.site, true, ctx.locals)
      if kind == "leaf" then
        return "__pe:when(" .. id .. ", " .. on_line(line_at(a.expr.offset), code_text(Flow.code_node(a.expr), a.expr.code)) .. ")"
      end
    end
    return code_lua(a.expr, ctx)
  end

  local function permitted(perm, lua)
    return perm and "(__Perms.allowed(" .. perm .. ") and " .. lua .. " or __Html.raw(''))" or lua
  end

  -- The component's own value of a name, when it is one the server has (a prop that may be a handler)
  local function forwarded(expr, ctx)
    local node = Flow.code_node(expr)
    if not (node and node.name) or (ctx.locals and ctx.locals[node.name]) then return nil end
    local var = ctx.site.scope[node.name]
    if not var then return nil end
    if not interactive then return node.name end
    local v = ctx.site.vals[var]
    return v and v.t == "static" and node.name or nil
  end

  emit_lua = function(node, ctx)
    if node.is_fragment then return "__Html.fragment({" .. children_lua(node.children, ctx) .. "})" end

    local perm
    local items = {}
    if node.is_component then
      for _, a in ipairs(node.attrs) do
        if a.name == "permission" then
          perm = attr_lua(a, ctx)
        elseif a.name ~= "key" then
          local lua
          if a.kind == "expr" and is_event_attr(a.name) and interactive and not ctx.block then
            local hid, need = P.n_handler, {}
            P.n_handler = hid + 1
            P.handlers[#P.handlers + 1] = { id = hid, js = LuaToJs.transpile_handler(a.expr.code, env_at(ctx, need, { final = true, in_handler = true }), attr_line(a)) }
            P.need.h[hid] = need
            lua = "__pe:handler(" .. hid .. ")"
          else
            lua = attr_lua(a, ctx)
          end
          items[#items + 1] = "[" .. lq(a.name) .. "] = " .. lua
        end
      end
      if #node.children > 0 then
        items[#items + 1] = "children = __Html.fragment({" .. children_lua(node.children, ctx, true) .. "})"
      end
      return permitted(perm, "__CompReg.render(" .. lq(C.resolve_component(node.tag)) .. ", {" .. table.concat(items, ", ") .. "})")
    end

    local events, reactive, forwards = {}, {}, {}
    local need = {}
    for _, a in ipairs(node.attrs) do
      if a.name == "permission" then
        perm = attr_lua(a, ctx)
      elseif is_event_attr(a.name) then
        if a.kind == "expr" and not ctx.block then
          local ev = dom_event_name(a.name)
          local name = forwarded(a.expr, ctx)
          if name then
            forwards[#forwards + 1] = "__Html.handler_attr(" .. name .. ", " .. lq(ev) .. ")"
          elseif interactive then
            local js = LuaToJs.transpile_handler(a.expr.code, env_at(ctx, need, { final = true, in_handler = true }), attr_line(a))
            local line, col = CompileError.line_col(src, a.offset)
            P.mappings[#P.mappings + 1] = { gen_line = 1, gen_col = 1, src_line = line, src_col = col }
            events[#events + 1] = { ev = ev, js = js }
          end
        end
      elseif a.name ~= "key" then
        local lua
        if a.kind == "expr" and is_dep(a.expr, ctx) then
          local js = code_js_of(a.expr, env_at(ctx, need), attr_line(a))
          reactive[#reactive + 1] = { name = a.name, js = "(s,p)=>{return " .. lua_attr_js(a.name, js) .. ";}" }
          lua = code_lua(a.expr, merged(ctx, { block = true }))
        else
          lua = attr_lua(a, ctx)
        end
        items[#items + 1] = "[" .. lq(a.name) .. "] = " .. lua
      end
    end
    if #events > 0 or #reactive > 0 then
      local eid = P.n_el
      P.n_el = eid + 1
      P.need.e[eid] = need
      items[#items + 1] = '["data-pe-e"] = ' .. (#need > 0 and "__pe:el(" .. eid .. ")" or '"' .. eid .. '"')
      for _, e in ipairs(events) do P.events[#P.events + 1] = { id = eid, ev = e.ev, js = e.js } end
      for _, r in ipairs(reactive) do P.attrs[#P.attrs + 1] = { id = eid, name = r.name, js = r.js } end
    end
    if #forwards > 0 then
      items[#items + 1] = '["data-pe-h"] = __Html.join_handlers({' .. table.concat(forwards, ", ") .. "})"
    end
    return permitted(perm, "__Html.element(" .. lq(node.tag) .. ", {" .. table.concat(items, ", ") .. "}, {"
      .. children_lua(node.children, ctx) .. "})")
  end

  -- ---------------------------------------------------------------------------------------------------------------
  -- The body

  if not interactive then
    new_pass()
    local ctx = { site = { scope = A.scope0, vals = {} } }
    local function render(id) return emit_lua(jsx_nodes[tonumber(id)], ctx) end
    local lines = {}
    for i, l in ipairs(fn.body_lines) do lines[i] = l:gsub("__LYN_JSX_(%d+)__", render) end
    return { interactive = false, lines = lines, render = render }
  end

  local function mark(item_stmt)
    local key = P.marked[item_stmt]
    if not key then
      P.marks = P.marks + 1
      key = P.marks
      P.marked[item_stmt] = key
      edit({ k = "before", from = item_stmt.s, to = item_stmt.s, text = "__pe:reach(" .. key .. ");" })
    end
    return key
  end

  -- The body's conditions and returns as JS statements. on.ret(item) and on.page(item) give the code for a return and
  -- a Page.* call (or nothing), and their need.
  local function flow_js(list, on)
    local js, need = {}, {}
    for _, item in ipairs(list) do
      if item.t == "goto" then
        raise("The browser can't follow goto here: what this component returns depends on state. Use if/else", item.stmt.s)
      elseif item.t == "loop" then
        raise("This return is in a loop, and what the component returns depends on state: the browser can't follow it. "
          .. "Find the value in the loop, and return after it", item.ret.stmt.s)
      elseif item.t == "ret" then
        local code, n = on.ret(item.ret)
        js[#js + 1] = "return " .. code
        need[#need + 1] = { r = n or {} }
        return js, need, true
      elseif item.t == "page" then
        local code, n = on.page(item)
        if code then
          js[#js + 1] = code
          for _, x in ipairs(n) do need[#need + 1] = x end
          return js, need, true
        end
      elseif item.t == "if" then
        local out, branches, any = {}, {}, false
        for k, b in ipairs(item.branches) do
          local c, cneed
          if b.cond then c, cneed = cond_js(b.cond, b.cond.sink, { scope = b.scope, vals = b.vals }, { in_handler = false }) end
          local bjs, bneed = flow_js(b.flow, on)
          any = any or #bjs > 0
          out[k] = (k > 1 and "else " or "") .. (c and "if(" .. c .. ")" or "") .. "{" .. table.concat(bjs, ";") .. "}"
          branches[k] = { c = cneed, f = bneed }
        end
        if any then
          js[#js + 1] = table.concat(out)
          need[#need + 1] = { i = branches }
        end
      end
    end
    return js, need, false
  end

  local function block_fn(js, done)
    return "(s,p)=>{" .. table.concat(js, ";") .. (done and "" or (#js > 0 and ";" or "") .. "return null") .. ";}"
  end

  -- A returned expression in the browser and, through edits, on the server
  local function root_return(ret)
    local need = {}
    local e = ret.expr
    P.return_parts = {}
    if not e or e.lit then return "null", need end
    local site = { scope = ret.scope, vals = ret.vals }
    local env = make_env(site, need, { strict = true, child = e.name ~= nil })
    if e.jsx then
      return emit_js(jsx_nodes[e.jsx], env), need
    elseif server_side(e, site) then
      local id = leaf_of(e, site)
      if id then return slot_js(need, id), need end
    end
    return expression_js(e, e.sink, env, nil, body_line(e.s)), need
  end

  local function emit_returns(root_start)
    local exits = {}
    local in_root = {}
    local function rets(list, root)
      for _, item in ipairs(list) do
        if item.ret then in_root[item.ret] = root end
        for _, b in ipairs(item.branches or {}) do rets(b.flow, root) end
      end
    end
    for i, item in ipairs(A.flow) do rets({ item }, root_start ~= nil and i >= root_start) end

    local root
    if root_start then
      local list = {}
      for i = root_start, #A.flow do list[#list + 1] = A.flow[i] end
      root = { list = list, id = P.n_block, ret = {} }
      P.n_block = root.id + 1
      local js, need, done = flow_js(list, { ret = root_return, page = function() return nil end })
      P.return_parts = nil
      P.blocks[#P.blocks + 1] = { id = root.id, js = block_fn(js, done) }
      P.need.b[root.id] = need
      exits[1] = root
    end
    for _, ret in ipairs(A.returns) do
      local e = ret.expr
      local rooted = in_root[ret]
      local site = { scope = ret.scope, vals = ret.vals, ret = ret.loop and ret or nil }
      if e then
        for _, ref in ipairs(e.sink.jsx) do
          local ctx = { site = site, locals = ref.locals, block = rooted or A.block_ids[ref.id], strict = rooted }
          local name = "__LYN_JSX_" .. ref.id .. "__"
          edit({ k = "replace", from = ref.s, to = ref.s + #name - 1, text = emit_lua(jsx_nodes[ref.id], ctx) })
        end
      end
      if rooted then
        local open = "__pe:wrap(__pe:block(" .. root.id .. ", "
        if e then around(e, open, "))")
        else edit({ k = "after_return", at = ret.stmt.e, text = " " .. open .. "nil))" }) end
        ret.exit = root
      elseif e and not e.lit then
        local exit = { ret = ret }
        exits[#exits + 1] = exit
        ret.exit = exit
      end
    end
    return exits, root
  end

  local function title_need(v, scope_site)
    local need = {}
    local env = make_env(scope_site, need, { strict = true })
    env.reading = "Page.title"
    return value_js(v, env), need
  end

  -- Page.title/head/redirect: again in the browser where a condition or a value of theirs depends on state
  local function page_effects(exits, root)
    local out = {}
    local function add(kind, js) out[#out + 1] = { kind = kind, js = js } end

    -- The title of the return that runs
    local chain, entries, plain = {}, {}, nil
    for _, exit in ipairs(exits) do
      if exit.ret and exit.ret.vals then
        local v = exit.ret.vals[Flow.TITLE]
        if v and A.dep(v) then
          local js, need = title_need(v, { scope = exit.ret.scope, vals = exit.ret.vals })
          exit.mark = P.marks + 1
          P.marks = exit.mark
          chain[#chain + 1] = { mark = exit.mark, js = js }
          entries[#entries + 1] = { m = exit.mark, n = need }
          plain = { js = js, need = need }
        end
      end
    end
    if root then
      local first, differs, any = nil, false, false
      local function scan(list)
        for _, item in ipairs(list) do
          if item.ret then
            local v = item.ret.vals[Flow.TITLE] or false
            if first == nil then first = v end
            if v ~= first or (v and A.dep(v)) then differs = true end
            any = any or v ~= false
          end
          for _, b in ipairs(item.branches or {}) do scan(b.flow) end
        end
      end
      scan(root.list)
      if not A.done then
        local v = A.final[Flow.TITLE] or false
        if first ~= nil and v ~= first or (v and A.dep(v)) then differs = true end
        any = any or v ~= false
      end
      if any and differs then
        local js, need, done = flow_js(root.list, {
          page = function() return nil end,
          ret = function(ret)
            local v = ret.vals[Flow.TITLE]
            if not v then return "null", {} end
            return title_need(v, { scope = ret.scope, vals = ret.vals })
          end,
        })
        if not done then
          local v = A.final[Flow.TITLE]
          local tjs, tneed = "null", {}
          if v then tjs, tneed = title_need(v, { scope = A.scope0, vals = A.final }) end
          js[#js + 1] = "return " .. tjs
          need[#need + 1] = { r = tneed }
        end
        root.mark = P.marks + 1
        P.marks = root.mark
        local body_js = "(()=>{" .. table.concat(js, ";") .. "})()"
        chain[#chain + 1] = { mark = root.mark, js = body_js }
        entries[#entries + 1] = { m = root.mark, n = { { i = { { f = need } } } } }
        plain = { js = body_js, need = need }
      end
    end
    if #chain > 0 then
      if #exits == 1 then
        exits[1].mark = nil
        P.always[#P.always + 1] = { i = { { f = plain.need } } }
        add("title", "(s,p)=>{return " .. plain.js .. ";}")
      else
        local parts = {}
        for _, c in ipairs(chain) do parts[#parts + 1] = "p.$m" .. c.mark .. "?" .. c.js .. ":" end
        for _, e in ipairs(entries) do P.always[#P.always + 1] = e end
        add("title", "(s,p)=>{return " .. table.concat(parts) .. "null;}")
      end
    end

    local function value(item)
      local need = {}
      local env = make_env({ scope = item.scope, vals = item.vals }, need, { strict = true })
      if item.arg.lit then return LuaToJs.transpile_expr(code_text(item.arg), env, body_line(item.stmt.s)), need end
      if not item.arg.name and not A.expr_dep(item.arg, item.arg.sink, item.scope, item.vals) and #item.arg.sink.jsx == 0 then
        local id = leaf_of(item.arg, item, item.arg.sink)
        if id then need[1] = id return "p.$" .. id, need end
      end
      return LuaToJs.transpile_expr(code_text(item.arg), env, body_line(item.stmt.s)), need
    end
    -- One Page.head/redirect call, inside `list` (the part of the body the browser follows)
    local function effect(item, list, at)
      local js, need, done = flow_js(list, {
        ret = function() return "null", {} end,
        page = function(it)
          if it ~= item then return nil end
          local v, n = value(it)
          return "return " .. v, n
        end,
      })
      local fn_js = table.concat(js, ";") .. (done and "" or ";return null")
      if at then
        local m = mark(at)
        P.always[#P.always + 1] = { m = m, n = { { i = { { f = need } } } } }
        add(item.kind, "(s,p)=>{if(!p.$m" .. m .. ")return null;" .. fn_js .. ";}")
      else
        P.always[#P.always + 1] = { i = { { f = need } } }
        add(item.kind, "(s,p)=>{" .. fn_js .. ";}")
      end
    end
    local function walk(list, outer, sure)
      for _, item in ipairs(list) do
        if item.t == "page" then
          if outer then
            effect(item, outer.list, not outer.sure and outer.at or nil)
          elseif item.dep then
            effect(item, { item }, not sure and item.stmt or nil)
          end
        elseif item.t == "if" then
          local o = outer or (item.dep and { list = { item }, at = item.stmt, sure = sure }) or nil
          for _, b in ipairs(item.branches) do walk(b.flow, o, false) end
        end
        if item.has_ret or item.t == "loop" or item.t == "goto" then sure = false end
      end
    end
    local before, after = {}, {}
    for _, item in ipairs(A.flow) do
      if root and (#after > 0 or item == root.list[1]) then after[#after + 1] = item else before[#before + 1] = item end
    end
    walk(before, nil, true)
    if root then
      local sure = true
      for _, item in ipairs(before) do if item.has_ret or item.t == "loop" or item.t == "goto" then sure = false end end
      walk(after, { list = root.list, at = root.list[1].stmt, sure = sure }, false)
    end
    return out
  end

  -- call(target, opts): what the browser fetches, and when
  local function call_specs()
    local out = {}
    local sure = {}
    local ok = true
    for _, item in ipairs(A.flow) do
      if item.t == "call" then sure[item.call] = ok end
      if item.has_ret or item.t == "loop" then ok = false end
    end
    for _, c in ipairs(A.calls) do
      local need = {}
      local args = {}
      for i = 1, 8 do args[i] = c.slots[i] and lq(c.slots[i]) or "false" end
      local head = "__pe:call({" .. table.concat(args, ", ") .. "}, "
      if c.opts then
        edit({ k = "replace", from = c.node.s, to = c.opts.s - 1, text = head })
      else
        edit({ k = "replace", from = c.node.s, to = c.node.e, text = head .. "{})" })
      end
      local env = make_env({ scope = c.scope, vals = c.vals }, need, { in_handler = true, strict = true })
      local function js_of(node) return (LuaToJs.transpile_expr(code_text(node), env, body_line(node.s))) end
      local opts_js = c.opts and js_of(c.opts) or "({})"
      -- Format expected by runtime/call.js: { vars = { data, status, error, loading, progress, errorData, code },
      -- url | fn, method, headers, body, credentials, lazy }
      local keys = { "data", "status", "error", "loading", false, "progress", "errorData", "code" }
      local vars = {}
      for i = 1, 8 do if keys[i] and c.slots[i] then vars[#vars + 1] = keys[i] .. ":" .. json.encode(c.slots[i]) end end
      local spec = { "vars:{" .. table.concat(vars, ",") .. "}" }
      local target = c.target
      if not target then raise("call() needs a URL or a function: call('/api/items') or call(save_item)", c.stmt.s) end
      local server = target.path and not (c.scope[target.path]) and C.resolve_server_fn(target.path)
      local is_fn = server or target.fn
      if server then
        -- A server function: run(...) calls it with run's arguments (an RPC, like calling it in a handler)
        env.on_server_call(server)
        spec[2] = "fn:(s,p,...__a)=>window.__lyn.callServer(" .. json.encode(server) .. ",__a)"
      elseif is_fn then
        spec[2] = "fn:(s,p,...__a)=>(" .. js_of(target) .. ")(...__a)"
      else
        spec[2] = "url:(s,p)=>(" .. js_of(target) .. ")"
      end
      local o = "(" .. opts_js .. ")"
      spec[#spec + 1] = "method:(s,p)=>(" .. o .. ".method||'GET')"
      spec[#spec + 1] = "headers:(s,p)=>(" .. o .. ".headers||null)"
      spec[#spec + 1] = "body:(s,p)=>(" .. o .. ".body??undefined)"
      -- fetch() takes "omit", "same-origin" or "include": the browser's default when the option is left out
      spec[#spec + 1] = "credentials:(s,p)=>(" .. o .. ".credentials||'same-origin')"
      -- lazy: as given; else a function target waits for run(), and so does a URL with a method other than GET/HEAD
      local default_lazy = is_fn and "true"
        or ("!['GET','HEAD'].includes(String(" .. o .. ".method||'GET').toUpperCase())")
      local lazy = o .. ".lazy!=null?" .. o .. ".lazy!==false:" .. default_lazy
      if sure[c] then
        for _, n in ipairs(need) do P.always[#P.always + 1] = n end
      else
        -- a return above it ran: there is nothing to fetch
        local m = mark(c.stmt)
        P.always[#P.always + 1] = { m = m, n = need }
        lazy = "!p.$m" .. m .. "||(" .. lazy .. ")"
      end
      spec[#spec + 1] = "lazy:(s,p)=>(" .. lazy .. ")"
      out[#out + 1] = "{" .. table.concat(spec, ",") .. "}"
    end
    return out
  end

  local function live_edits()
    for _, l in ipairs(A.lives) do
      local args = l.node.args
      local init = args[2] or args[1]
      local tail = ""
      if l.rpc_fn then
        local fqn = C.resolve_server_fn(l.rpc_fn)
        -- job_progress() is Lyn's own: the registry has an RPC for it that checks who may see the job
        if not fqn and l.rpc_fn == "job_progress" then fqn = "job_progress" end
        if fqn then C.server_functions[fqn] = true end
        tail = ", " .. lq(fqn or l.rpc_fn) .. ", {" .. one_line(l.rpc_args or "") .. "}"
      end
      if args[2] then
        edit({ k = "replace", from = l.node.s, to = args[1].s - 1, text = "__pe:live(" .. lq(l.name) .. ", " })
        edit({ k = "around", from = init.s, to = init.e, pre = "", post = tail })
      else
        edit({ k = "replace", from = l.node.s, to = init.s - 1, text = "__pe:live_auto(" .. lq(l.name) .. ", function() return " })
        edit({ k = "around", from = init.s, to = init.e, pre = "", post = " end" .. tail })
      end
    end
  end

  local exits, root, effects, specs
  local passes = 0
  repeat
    A.flagged = false
    passes = passes + 1
    new_pass()
    local root_start
    for i, item in ipairs(A.flow) do
      if reactive_return(item) then root_start = i break end
    end
    exits, root = emit_returns(root_start)
    live_edits()
    for _, m in ipairs(A.markup) do
      local final = setmetatable({}, { __index = function(_, var) return A.final[var] or m.vals[var] end })
      local ctx = { site = { scope = m.scope, vals = m.vals, final = final }, locals = m.locals, block = A.block_ids[m.id], strict = A.block_ids[m.id] }
      local pos = m.s
      local name = "__LYN_JSX_" .. m.id .. "__"
      edit({ k = "replace", from = pos, to = pos + #name - 1, text = emit_lua(jsx_nodes[m.id], ctx) })
    end
    effects = page_effects(exits, root)
    specs = call_specs()
  until not A.flagged or passes > #A.markup + 2

  for _, exit in ipairs(exits) do
    if exit ~= root then around(exit.ret.expr, "__pe:wrap(", exit.mark and ", " .. exit.mark .. ")" or ")") end
  end
  if root and root.mark then
    edit({ k = "before", from = root.list[1].stmt.s, to = root.list[1].stmt.s, text = "__pe:reach(" .. root.mark .. ");" })
  end

  local tail_code = ""
  if root and not A.done then tail_code = " return __pe:wrap(__pe:block(" .. root.id .. ", nil))" end
  local edits = {}
  for _, e in ipairs(P.edits) do
    if e.k == "after_return" then
      edits[#edits + 1] = { k = "around", from = e.at, to = e.at, pre = "", post = e.text }
    else
      edits[#edits + 1] = e
    end
  end
  local lines = apply_edits(body, edits)

  local prologue = { "local __pe = __CompCtx.new(" .. lq(fn.fqn) .. ")" }
  if #A.lives > 0 then prologue[2] = "__pe:begin_live()" end -- (before the body reads what its live values start with)
  for _, f in ipairs(P.free) do prologue[#prologue + 1] = "__pe:keep(" .. lq(f.key) .. ", " .. f.name .. ")" end
  if #P.leaves > 0 then
    local fns = {}
    for i, lua in ipairs(P.leaves) do fns[i] = "function() return " .. lua .. " end" end
    prologue[#prologue + 1] = "__pe.leaves = {" .. table.concat(fns, ", ") .. "}"
  end

  local needs = { e = {}, t = {}, b = {}, h = {}, always = #P.always > 0 and P.always or nil }
  for kind, list in pairs(P.need) do
    for id, need in pairs(list) do if #need > 0 then needs[kind][id] = need end end
    if next(needs[kind]) == nil then needs[kind] = nil end
  end

  local fields = {}
  local function field(name, list, open, close, item)
    if #list == 0 then return end
    local out = {}
    for i, x in ipairs(list) do out[i] = item(x) end
    fields[#fields + 1] = name .. ":" .. open .. table.concat(out, ",") .. close
  end
  local function by_id(x) return json.encode(tostring(x.id)) .. ":" .. x.js end
  field("events", P.events, "[", "]", function(x) return "{el:" .. x.id .. ",event:" .. json.encode(x.ev) .. ",fn:" .. x.js .. "}" end)
  field("texts", P.texts, "{", "}", by_id)
  field("attrs", P.attrs, "[", "]", function(x) return "{el:" .. x.id .. ",attr:" .. json.encode(x.name) .. ",fn:" .. x.js .. "}" end)
  field("blocks", P.blocks, "{", "}", by_id)
  field("handlers", P.handlers, "{", "}", by_id)
  if next(A.context_map) ~= nil then fields[#fields + 1] = "context:" .. json.encode(A.context_map) end
  if #A.lives > 0 then fields[#fields + 1] = "live:true" end
  field("calls", specs, "[", "]", function(x) return x end)
  field("page", effects, "[", "]", function(x) return "{kind:" .. json.encode(x.kind) .. ",fn:" .. x.js .. "}" end)
  if P.nav then fields[#fields + 1] = "nav:true" end

  return {
    interactive = true,
    lines = lines,
    prologue = table.concat(prologue, "; "):gsub(MARK, ""),
    tail = tail_code,
    needs = next(needs) and literal(needs) or nil,
    fields = fields,
    mappings = P.mappings,
  }
end

return M
