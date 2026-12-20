-- Follows a component's body statement by statement, to know what browser code can recompute.
--
-- The body runs once, on the server. For each place in it, this module knows the value of every local there: read
-- from state, known to the server only, or a tree of conditions built from the if/elseif/else that assign it. The
-- file compiler turns those values into JavaScript (and the returns into the markup the browser switches between).
--
-- A value is one of:
--   { t = "state" }                          a reactive variable
--   { t = "static", var, pos, expr, tree }   computed on the server; known there once the body has passed `pos`
--   { t = "lit", node }                      a constant
--   { t = "expr", node, scope, vals, dep }   an expression over the values at its place in the body
--   { t = "cond", cond, scope, vals, a, b, reach_a, reach_b }  `cond` ? a : b, from an if. reach_a, reach_b: the
--                                            conditions (values) under which that branch got to its end, when it can
--                                            return before that
--   { t = "code", stmt, var, vars, before }  what `var` is after running `stmt` (a loop, t.k = v) in the browser
--   { t = "handler", fn, scope }             a local function
--   { t = "run", idx }                       the run function of a call()
--   { t = "bad", msg, pos }                  nothing the browser can follow: an error when its code reads it
--
-- A condition that reads no state is the server's to decide: the browser gets its result, and no value that only a
-- branch it rules out needs.
local Parser = require("lyn.compiler.body_parser")
local str = require("lyn.util.str")

local M = {}

-- Page.title(...) is followed like an assignment to this variable
local TITLE = { name = "Page.title", title = true, key = "$title" }
M.TITLE = TITLE

local DECLARATIONS = { state = "state", use_state = "state", context = "context", live = "live", call = "call" }
-- Library functions that change their first argument
local MUTATORS = { ["table.insert"] = true, ["table.remove"] = true, ["table.sort"] = true }

local function copy(t, k, v)
  local out = {}
  for a, b in pairs(t) do out[a] = b end
  if k ~= nil then out[k] = v end
  return out
end

-- The parsed code of a JSX {...}: its expression node (or false), kept on the JSX expression
function M.code_node(expr)
  if expr.parsed == nil then
    local node, toks = Parser.parse_expr(expr.code or "")
    expr.parsed = node or false
    expr.toks = toks
  end
  return expr.parsed
end

local function merge_names(a, b)
  if not a then return b end
  if not b then return a end
  local out = copy(a)
  for k in pairs(b) do out[k] = true end
  return out
end

-- opts: { body, params = { names }, jsx_nodes, is_server_fn(name), raise(msg, pos) }
function M.analyze(opts)
  local body = opts.body
  local stmts, err = Parser.parse_body(body)
  if not stmts then return nil, err end

  local A = {
    stmts = stmts,
    body = body,
    vars = {},
    free = {},            -- names read that are no variable of the component
    states = {}, contexts = {}, lives = {}, calls = {}, state_names = {}, context_map = {},
    edits = {},           -- { from, to, text }: replacements in the server's code
    markup = {},          -- markup in statements other than return: { id, stmt, scope, vals, locals }
    returns = {},         -- every return of the component: { stmt, expr, scope, vals }
    flow = {},
    latest = {},          -- var -> the value assigned last
    block_ids = {},       -- JSX the browser renders as part of a value (set while compiling)
    interactive = false,
  }
  local raise = opts.raise

  -- -------------------------------------------------------------------------------------------------------------
  -- 1. Names: which variable each local is, and which of them event handlers change

  local by_name = {}
  local function new_var(name, stmt, ctx, param)
    local var = { name = name, top = ctx.top, loop = ctx.loop, param = param, pos = stmt and stmt.e or 0, id = #A.vars + 1 }
    local same = by_name[name] or 0
    by_name[name] = same + 1
    var.key = same == 0 and name or (name .. "$$" .. (same + 1))
    A.vars[#A.vars + 1] = var
    return var
  end
  function A.unique(var) return by_name[var.name] == 1 and not A.free[var.name] end

  local function note_free(sink, scope, locals)
    for _, r in ipairs(sink.reads) do
      if not scope[r.name] and not (locals and locals[r.name]) then A.free[r.name] = true end
    end
  end

  local function handler_writes(sink, scope, locals)
    for _, w in ipairs(sink.writes) do
      local var = scope[w.name]
      if var and not (locals and locals[w.name]) then
        var.handled = true
        if w.kind == "=" then var.mutated = true end
      end
    end
  end

  -- The statement of the body that gives a variable a new value: directly, or in a function inside an expression
  local function body_writes(sink, scope, stmt)
    for _, w in ipairs(sink.writes) do
      local var = w.kind == "=" and scope[w.name]
      if var then var.assigned = var.assigned or stmt end
    end
  end

  local function is_event(attr) return attr.kind == "expr" and attr.name:match("^on[A-Z]") ~= nil end
  M.is_event = is_event

  local function scan_markup(id, scope, locals)
    local node = opts.jsx_nodes[id]
    if not node then return end
    local function code(expr, event)
      local n = M.code_node(expr)
      if not n then
        if event then A.interactive = true end
        for sub in pairs(expr.jsx or {}) do scan_markup(sub, scope, locals) end
        return
      end
      note_free(n.sink, scope, locals)
      if event then
        A.interactive = true
        handler_writes(n.sink, scope, locals)
      end
      for _, ref in ipairs(n.sink.jsx) do scan_markup(ref.id, scope, merge_names(locals, ref.locals)) end
    end
    local function element(el)
      for _, a in ipairs(el.attrs or {}) do
        if a.kind == "expr" then code(a.expr, is_event(a)) end
      end
      for _, c in ipairs(el.children or {}) do
        if c.kind == "element" then element(c) elseif c.kind == "expr" then code(c, false) end
      end
    end
    element(node)
  end

  local function names_expr(node, scope)
    note_free(node.sink, scope)
    for _, ref in ipairs(node.sink.jsx) do scan_markup(ref.id, scope, ref.locals) end
  end

  local names_block
  local function names_stmt(stmt, scope, ctx)
    stmt.scope = scope
    if stmt.k == "local" then
      for _, e in ipairs(stmt.exprs) do names_expr(e, scope) end
      local decl = #stmt.exprs == 1 and stmt.exprs[1].call and not stmt.exprs[1].paren and DECLARATIONS[stmt.exprs[1].callee or ""]
        and not scope[stmt.exprs[1].callee] and DECLARATIONS[stmt.exprs[1].callee]
      if decl then
        if not ctx.top then
          raise(decl .. "() must be declared at the top level of a component, not inside if, a loop or a block: "
            .. "state(), context(), live() and call() run once for each visit", stmt.s)
        end
        stmt.decl = decl
        if decl == "call" then -- (the function it is given runs in the browser)
          for _, w in ipairs(stmt.exprs[1].sink.writes) do if scope[w.name] then scope[w.name].handled = true end end
        end
      else
        for _, e in ipairs(stmt.exprs) do body_writes(e.sink, scope, stmt) end
      end
      stmt.vars = {}
      for _, nm in ipairs(stmt.names) do
        local var = new_var(nm.v, stmt, ctx)
        stmt.vars[#stmt.vars + 1] = var
        scope = copy(scope, nm.v, var)
      end
    elseif stmt.k == "localfn" then
      local var = new_var(stmt.name, stmt, ctx)
      stmt.var = var
      scope = copy(scope, stmt.name, var)
      stmt.inner = scope
      names_expr(stmt.fn, scope)
      handler_writes(stmt.fn.sink, scope)
    elseif stmt.k == "assign" then
      names_expr({ sink = stmt.lhs }, scope)
      body_writes(stmt.lhs, scope, stmt)
      for _, e in ipairs(stmt.exprs) do
        names_expr(e, scope)
        body_writes(e.sink, scope, stmt)
      end
    elseif stmt.k == "call" then
      names_expr(stmt.expr, scope)
      body_writes(stmt.expr.sink, scope, stmt)
    elseif stmt.k == "return" then
      for _, e in ipairs(stmt.exprs) do names_expr(e, scope) end
    elseif stmt.k == "if" then
      local inner = { loop = ctx.loop }
      for _, b in ipairs(stmt.branches) do
        if b.cond then
          names_expr(b.cond, scope)
          body_writes(b.cond.sink, scope, stmt)
        end
        names_block(b.body, scope, inner)
      end
    elseif stmt.k == "do" then
      names_block(stmt.body, scope, { loop = ctx.loop })
    elseif stmt.k == "loop" then
      for _, e in ipairs(stmt.head) do names_expr(e, scope) end
      local inner, ictx = scope, { loop = true }
      stmt.var_list = {}
      for _, nm in ipairs(stmt.vars) do
        local var = new_var(nm, stmt, ictx)
        stmt.var_list[#stmt.var_list + 1] = var
        inner = copy(inner, nm, var)
      end
      stmt.inner = names_block(stmt.body, inner, ictx)
      if stmt.tail then names_expr(stmt.tail, stmt.inner) end
    end
    return scope
  end
  names_block = function(list, scope, ctx)
    for _, stmt in ipairs(list) do scope = names_stmt(stmt, scope, ctx) end
    return scope
  end

  local scope0, vals0 = {}, {}
  for _, name in ipairs(opts.params) do
    local var = new_var(name, nil, { top = true }, true)
    scope0[name] = var
    vals0[var] = { t = "static", var = var, pos = 0, param = true }
    A.latest[var] = vals0[var]
  end
  names_block(stmts, scope0, { top = true })

  local function computed_error(var, stmt)
    raise('state variable "' .. var.name .. '" is computed in the component body and also changed in an event handler. '
      .. "Change it in one place: compute it in the body, or let handlers change it and compute a second variable from it",
      stmt.s)
  end

  -- `local x = state(init)` is `local x = (init)` when the body assigns x: it is computed, so it is an ordinary local
  -- from here on, which the browser recomputes when it depends on state. One that a handler changes too is an error:
  -- the next change of state would overwrite what the handler set.
  for _, stmt in ipairs(stmts) do
    local var = stmt.decl == "state" and #stmt.names == 1 and stmt.vars[1]
    if var and var.assigned then
      if var.handled then computed_error(var, var.assigned) end
      local node = stmt.exprs[1]
      local init = node.args[1]
      local function put(from, to, text) A.edits[#A.edits + 1] = { k = "replace", from = from, to = to, text = text } end
      if not init then
        put(node.s, node.e - 1, "(nil") -- (the `)` stays: what is added behind the statement goes after it)
      elseif init.e == node.e then -- state "x", state { ... }
        put(node.s, init.s - 1, "")
      else
        put(node.s, init.s - 1, "(")
        if init.e + 1 < node.e then put(init.e + 1, node.e - 1, "") end
      end
      local sink = copy(node.sink, "reads", {})
      for _, r in ipairs(node.sink.reads) do
        if init and r.s >= init.s and r.s <= init.e then sink.reads[#sink.reads + 1] = r end
      end
      if init then init.sink = sink end
      stmt.decl, stmt.exprs = nil, { init }
    elseif stmt.decl then
      A.interactive = true
    end
  end

  -- A local a handler changes is state: it has to be one of the component's own, at the top of its body
  for _, var in ipairs(A.vars) do
    if var.mutated and not var.param then A.interactive = true end
  end
  A.scope0, A.names = scope0, by_name
  if not A.interactive then
    return A
  end

  -- -------------------------------------------------------------------------------------------------------------
  -- 2. What depends on state

  local memo = {}
  function A.flag(id)
    if not A.block_ids[id] then
      A.block_ids[id] = true
      A.flagged = true
      memo = {}
    end
  end

  local dep, expr_dep

  -- Whether calling a local function gives something that depends on state. The second result: it can't run while
  -- the browser renders (it calls the server, or changes state).
  local in_handler = {}
  local function handler_dep(v, vals)
    if in_handler[v] then return false end
    in_handler[v] = true
    local found, impure = false, #v.fn.sink.writes > 0
    for _, r in ipairs(v.fn.sink.reads) do
      local var = v.scope[r.name]
      local value = var and vals[var]
      if value and value.t == "handler" then
        local d, i = handler_dep(value, vals)
        found, impure = found or d, impure or i
      elseif value then
        found = found or dep(value)
      elseif r.call and not var and opts.is_server_fn(r.name) then
        impure = true
      end
    end
    if v.fn.sink.page_path then found = true end
    in_handler[v] = nil
    return found, impure
  end

  dep = function(v)
    local t = v.t
    if t == "state" or t == "run" or t == "code" or t == "bad" then return true end
    if t == "static" or t == "lit" or t == "handler" then return false end
    if memo[v] ~= nil then return memo[v] end
    memo[v] = false
    local d
    if t == "expr" then
      d = v.dep or false
      for _, ref in ipairs(v.node.sink.jsx) do d = d or A.block_ids[ref.id] or false end
    else
      d = v.cond.dep or dep(v.a) or dep(v.b)
    end
    memo[v] = d
    return d
  end
  A.dep = dep

  -- Whether the code of an expression node (or a part of one) depends on state; its markup doesn't count.
  -- lenient: a call of a local function the browser can't run while rendering doesn't either.
  expr_dep = function(node, sink, scope, vals, locals, lenient)
    for _, r in ipairs(sink.reads) do
      if r.s >= node.s and r.s <= node.e and not (locals and locals[r.name]) then
        local var = scope[r.name]
        local v = var and vals[var]
        if v and v.t == "handler" then
          if r.call then
            local d, impure = handler_dep(v, vals)
            if d and not (lenient and impure) then return true end
          end
        elseif v and dep(v) then
          return true
        end
      end
    end
    for _, at in ipairs(sink.page_path or {}) do
      if at >= node.s and at <= node.e then return true end
    end
    return false
  end
  A.expr_dep = expr_dep

  -- Markup with a handler, or that reads state
  local function markup_live(id, scope, vals, locals)
    local node = opts.jsx_nodes[id]
    local function code(expr)
      local n = M.code_node(expr)
      if not n then return true end
      if expr_dep(n, n.sink, scope, vals, locals, true) then return true end
      for _, ref in ipairs(n.sink.jsx) do
        if markup_live(ref.id, scope, vals, merge_names(locals, ref.locals)) then return true end
      end
      return false
    end
    local function element(el)
      for _, a in ipairs(el.attrs or {}) do
        if is_event(a) or (a.kind == "expr" and code(a.expr)) then return true end
      end
      for _, c in ipairs(el.children or {}) do
        if (c.kind == "element" and element(c)) or (c.kind == "expr" and code(c)) then return true end
      end
      return false
    end
    return node ~= nil and element(node)
  end

  -- -------------------------------------------------------------------------------------------------------------
  -- 3. The statements, in order

  local late = false      -- past a return that depends on state
  local jump              -- past a goto: { pos, dep }

  local function set(vals, var, v)
    A.latest[var] = v
    return copy(vals, var, v)
  end

  -- Changes to the server's code: from..to replaced; text before or after an expression; text after a statement
  local function edit(from, to, text) A.edits[#A.edits + 1] = { k = "replace", from = from, to = to, text = text } end
  local function around(s, e, pre, post) A.edits[#A.edits + 1] = { k = "around", from = s, to = e, pre = pre, post = post } end
  local function after(pos, text) A.edits[#A.edits + 1] = { k = "after", from = pos, to = pos, text = text } end

  local q = function(s) return string.format("%q", s) end

  local function note_markup(node, stmt, scope, vals, in_loop)
    for _, ref in ipairs(node.sink.jsx) do
      A.markup[#A.markup + 1] = { id = ref.id, s = ref.s, stmt = stmt, scope = scope, vals = vals, locals = ref.locals, loop = in_loop }
    end
  end

  local function text_of(node) return body:sub(node.s, node.e) end

  local function eval(node, stmt, scope, vals, ctx, var)
    -- (a constant of the body's goes to the browser as a value, like any other: only where it is read)
    local small = node.lit and ({ ["nil"] = 1, ["true"] = 1, ["false"] = 1, ["0"] = 1, ["1"] = 1, ['""'] = 1, ["''"] = 1 })[text_of(node)]
    if node.lit and (small or ctx.reactive) then return { t = "lit", node = node } end
    local d = expr_dep(node, node.sink, scope, vals)
    if jump and (d or ctx.reactive or jump.dep) then
      return { t = "bad", pos = stmt.s, msg = "is assigned after a goto, which the browser can't follow. Use if/else" }
    end
    local name_var = node.name and scope[node.name]
    if name_var and vals[name_var] and vals[name_var].t ~= "state" then return vals[name_var] end
    if d or ctx.reactive or #node.sink.jsx > 0 then
      return { t = "expr", node = node, scope = scope, vals = vals, dep = d, pos = stmt.e, at = stmt.s }
    end
    return { t = "static", late = late, var = var, pos = stmt.e, at = stmt.s, expr = { node = node, scope = scope, vals = vals } }
  end

  local function state_error(var, stmt, why)
    raise("'" .. var.name .. "' is state (an event handler changes it, or it is declared with "
      .. (var.kind or "state") .. "()), and " .. why .. ". The body runs once, on the server, so the browser would not do "
      .. "this again when the state changes. Change it in the event handler, or give the computed value a local of its own", stmt.s)
  end

  -- An assignment in the body to a reactive variable gives it its first value
  local function assign_state(var, stmt, d, ctx, at)
    if var.kind ~= "state" then
      raise("'" .. var.name .. "' is declared with " .. var.kind .. "(): change it in an event handler, not in the body", stmt.s)
    end
    if at and var.handled and (ctx.reactive or d) then computed_error(var, stmt) end
    if ctx.reactive then state_error(var, stmt, "this assignment is in an `if` (or a loop) that depends on state") end
    if d then state_error(var, stmt, "what is assigned here depends on state") end
    if late then state_error(var, stmt, "a return above, which depends on state, can skip this assignment") end
    if at then after(at, "__pe:state(" .. q(var.name) .. ", " .. var.name .. ");") end
  end

  -- The value of a table (or a local a loop changes) that `stmt` changes in place
  local function in_place(var, vals, stmt, scope, vars)
    return { t = "code", stmt = stmt, var = var, vars = vars, before = vals, scope = scope, pos = stmt.s }
  end

  -- var is changed in place by stmt (t.k = v, table.insert(t, v))
  local function mutate(var, stmt, d, scope, vals, ctx)
    local v = vals[var]
    if not v then return vals end
    if v.t == "state" then
      if d or ctx.reactive or late then assign_state(var, stmt, d, ctx) end
      return vals
    end
    if d or ctx.reactive or dep(v) then return set(vals, var, in_place(var, vals, stmt, scope, { var })) end
    if v.t == "static" or v.t == "lit" then
      return set(vals, var, { t = "static", late = late, var = var, pos = stmt.e, at = stmt.s, param = v.param, changed = true })
    end
    return vals
  end

  -- What functions inside an expression assign (table_map(rows, function(r) total = total + 1 end))
  local function closure_writes(sink, stmt, scope, vals, ctx, d)
    for _, w in ipairs(sink.writes) do
      local var = w.closure and scope[w.name]
      if var and vals[var] and vals[var].t ~= "handler" then
        if vals[var].t == "state" then
          assign_state(var, stmt, d, ctx, w.kind == "=" and stmt.e or nil)
        elseif d or ctx.reactive then
          vals = set(vals, var, { t = "bad", pos = stmt.s, msg = "is changed by a function inside an expression that "
            .. "depends on state. Compute it with an expression (table_reduce, table_filter) or a loop" })
        else
          vals = set(vals, var, { t = "static", late = late, var = var, pos = stmt.e, at = stmt.s, changed = true })
        end
      end
    end
    return vals
  end

  local function page_call(node)
    local kind = node.call and node.callee and node.callee:match("^Page%.(%a+)$")
    if (kind == "title" or kind == "head" or kind == "redirect") and node.args[1] then return kind end
  end

  local exec_block

  -- Declares state()/context()/live()/call() variables
  local function declare(stmt, vals)
    local node = stmt.exprs[1]
    local decl = stmt.decl
    if late then
      raise("'" .. stmt.names[1].v .. "' is declared after a return that depends on state, so a page that starts with "
        .. "that return would not have it. Declare " .. decl .. "() above the first `if` that returns", stmt.s)
    end
    local function register(var, kind)
      if scope0[var.name] then
        raise(kind .. "() variable '" .. var.name .. "' collides with component parameter", stmt.s)
      end
      if A.state_names[var.name] then raise("Duplicate reactive state variable '" .. var.name .. "'", stmt.s) end
      A.state_names[var.name] = kind
      var.kind = kind
      vals = set(vals, var, { t = "state", var = var })
    end
    local args = node.args
    -- `state(` -> `__pe:state("x", `
    local function call_as(prefix, none)
      if not args[1] then
        edit(node.s, node.e, prefix .. none .. ")")
      else
        edit(node.s, args[1].s - 1, prefix)
        if args[#args].e == node.e then around(node.s, node.e, "", ")") end
      end
    end
    if decl ~= "call" and #stmt.names > 1 then
      raise(decl .. "() gives one value: local " .. stmt.names[1].v .. " = " .. decl .. "(...)", stmt.s)
    end
    local var = stmt.vars[1]
    if decl == "state" then
      register(var, "state")
      A.states[#A.states + 1] = { name = var.name }
      call_as("__pe:state(" .. q(var.name) .. ", ", "nil")
    elseif decl == "context" then
      local key = args[1] and args[1].lit and text_of(args[1]):match("^['\"]([A-Za-z_][%w_%.%-]*)['\"]$")
      if not key then raise("context() requires a valid string key (letters, digits, _, ., -)", stmt.s) end
      register(var, "context")
      A.contexts[#A.contexts + 1] = { name = var.name, key = key }
      A.context_map[var.name] = key
      call_as("__pe:context(" .. q(var.name) .. ", ", "nil")
    elseif decl == "live" then
      if not args[1] then raise("live() needs a query: live(list_orders()), or live('orders', list_orders())", stmt.s) end
      if args[2] and expr_dep(args[1], node.sink, stmt.scope, vals) then
        raise("The channel of live() reads state, but a page subscribes once, when it loads: it would stay on the first "
          .. "channel. Give the component the value as a parameter (a page at /jobs/{job_id}) and go there with "
          .. "navigate()", args[1].s)
      end
      register(var, "live")
      local init = args[2] or args[1]
      local rpc, rpc_args = text_of(init):match("^([a-z_][%w_]*)%s*%((.*)%)$")
      A.lives[#A.lives + 1] = { name = var.name, rpc_fn = rpc, channel = args[2] and text_of(args[1]) or nil,
        init = text_of(init), rpc_args = rpc_args, node = node }
    else
      if #stmt.names > 8 then raise("call() destructures between 1 and 8 variables", stmt.s) end
      local entry = { idx = #A.calls, slots = {}, node = node, scope = stmt.scope, vals = vals, stmt = stmt,
        target = args[1], opts = args[2], names = {} }
      for i, v in ipairs(stmt.vars) do
        entry.names[i] = v.name
        if v.name ~= "_" then
          entry.slots[i] = v.name
          if i == 5 then
            vals = set(vals, v, { t = "run", idx = entry.idx })
          else
            register(v, "call")
          end
        end
      end
      A.calls[#A.calls + 1] = entry
      return vals, entry
    end
    return vals
  end

  local function exec_loop(stmt, vals, ctx, flow)
    local scope = stmt.scope
    local inner = {}        -- variables of the loop itself
    for _, v in ipairs(stmt.var_list) do inner[v] = true end
    local depset, changed, all = {}, false, ctx.reactive
    local assigned, order, rets, titles = {}, {}, {}, {}
    local ivals = vals

    local function node_dep(node, sc, sink, locals)
      sink = sink or node.sink
      for _, r in ipairs(sink.reads) do
        local var = not (locals and locals[r.name]) and sc[r.name]
        if var and depset[var] then return true end
      end
      if expr_dep({ s = 0, e = math.huge }, sink, sc, vals, locals) then return true end
      for _, ref in ipairs(sink.jsx) do
        if markup_live(ref.id, sc, vals, ref.locals) then return true end
      end
      return false
    end
    local function hit(var, d, stmt2)
      if not var then return end
      if not inner[var] and not assigned[var] then
        assigned[var] = { stmt = stmt2 }
        order[#order + 1] = var
      end
      if d and not depset[var] then
        depset[var] = true
        changed = true
      end
    end
    local walk
    local function closures(sink, sc, d)
      for _, w in ipairs(sink.writes) do
        if w.closure then hit(sc[w.name], d) end
      end
    end
    walk = function(list, guard)
      for _, s in ipairs(list) do
        local sc = s.scope
        if s.k == "local" then
          for i, var in ipairs(s.vars) do
            inner[var] = true
            local e = s.exprs[i] or s.exprs[#s.exprs]
            hit(var, guard or (e and node_dep(e, sc)), s)
          end
          for _, e in ipairs(s.exprs) do closures(e.sink, sc, guard or node_dep(e, sc)) end
        elseif s.k == "localfn" then
          inner[s.var] = true
          hit(s.var, guard or node_dep(s.fn, s.inner), s)
        elseif s.k == "assign" then
          local d = guard or node_dep({}, sc, s.lhs)
          for _, e in ipairs(s.exprs) do
            d = node_dep(e, sc) or d
            closures(e.sink, sc, d)
          end
          for _, t in ipairs(s.targets) do hit(sc[t.name], d, s) end
        elseif s.k == "call" then
          local d = guard or node_dep(s.expr, sc)
          closures(s.expr.sink, sc, d)
          if MUTATORS[s.expr.callee or ""] and s.expr.args[1] and s.expr.args[1].name then
            hit(sc[s.expr.args[1].name], d, s)
          end
          if page_call(s.expr) then titles[#titles + 1] = { node = s.expr, dep = d, stmt = s } end
        elseif s.k == "return" then
          local d = guard
          for _, e in ipairs(s.exprs) do d = d or expr_dep(e, e.sink, sc, vals) end
          rets[s] = rets[s] or d or false
          if d then rets[s] = true end
        elseif s.k == "break" or s.k == "goto" then
          if guard and not all then all, changed = true, true end
        elseif s.k == "if" then
          local g = guard
          for _, b in ipairs(s.branches) do
            if b.cond then
              g = g or node_dep(b.cond, sc)
              closures(b.cond.sink, sc, g)
            end
            walk(b.body, g)
          end
        elseif s.k == "do" then
          walk(s.body, guard)
        elseif s.k == "loop" then
          for _, v in ipairs(s.var_list) do inner[v] = true end
          local g = guard
          for _, e in ipairs(s.head) do g = g or node_dep(e, sc) end
          if s.tail then g = g or node_dep(s.tail, s.inner) end
          for _, v in ipairs(s.var_list) do hit(v, g, s) end
          walk(s.body, g)
        end
      end
    end
    for _, e in ipairs(stmt.head) do
      if node_dep(e, scope) then all = true end
      closures(e.sink, scope, all)
    end
    repeat
      changed = false
      if stmt.tail and not all and node_dep(stmt.tail, stmt.inner) then all = true end
      for _, v in ipairs(stmt.var_list) do hit(v, all, stmt) end
      titles, rets = {}, {}
      walk(stmt.body, all)
    until not changed

    for _, t in ipairs(titles) do
      if t.dep then
        raise(t.node.callee .. "() is in a loop that depends on state, which the browser can't follow. Compute its value "
          .. "first (a local the loop assigns), and call it after the loop", t.stmt.s)
      end
    end

    -- Inside the loop: its variables, and what it assigns, have no single value
    for var in pairs(inner) do ivals = copy(ivals, var, { t = "static", late = late, var = var, pos = stmt.s, loop = true }) end
    for _, var in ipairs(order) do
      if ivals[var] and ivals[var].t ~= "state" then ivals = copy(ivals, var, { t = "static", late = late, var = var, pos = stmt.s, loop = true }) end
    end
    local function sites(list)
      for _, s in ipairs(list) do
        if s.k == "localfn" then
          ivals = copy(ivals, s.var, { t = "handler", fn = s.fn, scope = s.inner, stmt = s })
          if s.arrow then edit(s.s, s.e, "") end
        end
        for _, e in ipairs(s.exprs or {}) do
          if s.k ~= "return" then note_markup(e, stmt, s.scope, ivals, true) end
        end
        if s.lhs then note_markup({ sink = s.lhs }, stmt, s.scope, ivals, true) end
        if s.k == "call" then note_markup(s.expr, stmt, s.scope, ivals, true) end
        if s.k == "return" then
          local r = { stmt = s, expr = s.exprs[1], scope = s.scope, vals = ivals, loop = true }
          A.returns[#A.returns + 1] = r
          flow[#flow + 1] = { t = "loop", dep = rets[s], ret = r, stmt = stmt }
        end
        for _, b in ipairs(s.branches or {}) do
          if b.cond then note_markup(b.cond, stmt, s.scope, ivals, true) end
          sites(b.body)
        end
        for _, e in ipairs(s.head or {}) do note_markup(e, stmt, s.scope, ivals, true) end
        if type(s.body) == "table" then sites(s.body) end
      end
    end
    sites(stmt.body)
    for _, e in ipairs(stmt.head) do note_markup(e, stmt, scope, vals, true) end

    local out = vals
    for _, t in ipairs(titles) do
      out = set(out, TITLE, { t = "static", late = late, var = TITLE, pos = stmt.e, at = stmt.s, wrap = t.node.args[1] })
    end
    local changes = {}
    for _, var in ipairs(order) do
      if vals[var] and vals[var].t ~= "handler" and vals[var].t ~= "state" and vals[var].t ~= "run" then changes[#changes + 1] = var end
    end
    for _, var in ipairs(order) do
      local v = vals[var]
      if v and v.t == "state" then
        assign_state(var, assigned[var].stmt or stmt, depset[var] or all, ctx, stmt.e)
      elseif v and v.t ~= "handler" and v.t ~= "run" then
        if jump and (depset[var] or all or jump.dep) then
          out = set(out, var, { t = "bad", pos = stmt.s, msg = "is assigned after a goto, which the browser can't follow. Use if/else" })
        elseif depset[var] or all or dep(v) then
          out = set(out, var, in_place(var, vals, stmt, scope, changes))
        else
          out = set(out, var, { t = "static", late = late, var = var, pos = stmt.e, at = stmt.s, changed = true })
        end
      end
    end
    return out
  end

  -- What has to hold to get past an if, when one of its branches can return: a value that is true or false
  local YES, NO = { t = "truth", yes = true }, { t = "truth", yes = false }
  local function reach_after(item, has_else)
    local tree, some = has_else and NO or YES, false
    for k = #item.branches, 1, -1 do
      local b = item.branches[k]
      local goes_on = b.done and NO or b.reach and { t = "all", list = b.reach } or YES
      some = some or b.done or b.reach ~= nil
      if b.cond then
        tree = { t = "cond", cond = b.cond, scope = b.scope, vals = b.vals, a = goes_on, b = tree }
      else
        tree = goes_on
      end
    end
    return some and { tree } or nil
  end

  local function exec_if(stmt, vals, ctx, flow)
    local item = { t = "if", stmt = stmt, branches = {}, dep = false }
    local reactive, has_else, all_done = ctx.reactive, false, true
    local late_before, late_after = late, late
    for k, b in ipairs(stmt.branches) do
      if b.cond then
        b.cond.dep = expr_dep(b.cond, b.cond.sink, stmt.scope, vals)
        note_markup(b.cond, stmt, stmt.scope, vals)
        vals = closure_writes(b.cond.sink, stmt, stmt.scope, vals, ctx, b.cond.dep)
        item.dep = item.dep or b.cond.dep
        reactive = reactive or b.cond.dep
      else
        has_else = true
      end
      local f = {}
      late = late_before
      local v, done, reach = exec_block(b.body, vals, { reactive = reactive }, f)
      if not done then late_after = late_after or late end
      item.branches[k] = { cond = b.cond, scope = stmt.scope, vals = vals, flow = f, done = done, out = v, reach = reach, from = b.from, to = b.to }
      all_done = all_done and done
      for _, i in ipairs(f) do
        if i.t == "ret" or i.has_ret or i.t == "loop" then item.has_ret = true end
      end
    end
    flow[#flow + 1] = item
    late = late_after or (item.dep and item.has_ret) or false
    if has_else and all_done then return vals, true end

    -- Each variable after the chain: the value of the branch that ran (one that returned doesn't get here)
    local out = vals
    local n = #item.branches
    local keys = { TITLE }
    for _, var in ipairs(A.vars) do if vals[var] then keys[#keys + 1] = var end end
    for _, var in ipairs(keys) do
      local base = vals[var]
      local tree, leaves, tail
      if not has_else then tree = base or { t = "unset" } end
      leaves = { tree }
      for k = n, 1, -1 do
        local b = item.branches[k]
        if not b.done then
          local a = b.out[var] or { t = "unset" }
          if a.t == "unset" and base == nil and tree and tree.t == "unset" then a = tree end
          leaves[#leaves + 1] = a
          if tree == nil then
            tree, tail = a, b.reach
          elseif a ~= tree then
            tree = { t = "cond", cond = b.cond, scope = b.scope, vals = b.vals, a = a, b = tree,
              reach_a = b.reach, reach_b = tail, stmt = stmt }
            tail = nil
          else
            tail = nil
          end
        elseif tree and b.cond then
          -- (it returned: the values of the branches after it are only there when its condition is false)
          tail = { tail and { t = "all", list = tail } or YES,
            { t = "cond", cond = b.cond, scope = b.scope, vals = b.vals, a = NO, b = YES } }
        end
      end
      if tree and tree ~= base and not (tree.t == "unset" and base == nil) then
        local plain = not ctx.reactive and not item.dep and tree.t == "cond" and var ~= TITLE
        for _, l in ipairs(leaves) do plain = plain and (l.t == "static" or l.t == "lit") end
        if plain then tree = { t = "static", late = late, var = var, pos = stmt.e, at = stmt.s, tree = tree } end
        out = set(out, var, tree)
      end
    end
    return out, false, reach_after(item, has_else)
  end

  exec_block = function(list, vals, ctx, flow)
    local done = false
    local reach -- what has to hold to get here: one value for each if that can return
    local function narrow(more)
      for _, v in ipairs(more or {}) do
        reach = reach or {}
        reach[#reach + 1] = v
      end
    end
    for _, stmt in ipairs(list) do
      local scope = stmt.scope
      if done and stmt.k ~= "label" then -- nothing gets here, but a goto to a label below
      elseif stmt.k == "label" then
        done = false
      elseif stmt.decl then
        local call
        vals, call = declare(stmt, vals)
        if call then flow[#flow + 1] = { t = "call", call = call, stmt = stmt } end
      elseif stmt.k == "local" or stmt.k == "assign" then
        local before = vals
        local values, d = {}, {}
        local n = stmt.k == "local" and #stmt.names or #stmt.targets
        if stmt.lhs then note_markup({ sink = stmt.lhs }, stmt, scope, before) end
        for i, e in ipairs(stmt.exprs) do
          note_markup(e, stmt, scope, before)
          d[i] = expr_dep(e, e.sink, scope, before)
          vals = closure_writes(e.sink, stmt, scope, vals, ctx, d[i])
        end
        for i = 1, n do
          local e = stmt.exprs[i]
          local var = stmt.k == "local" and stmt.vars[i] or (stmt.targets[i].simple and scope[stmt.targets[i].name]) or nil
          local last = stmt.exprs[#stmt.exprs]
          if e and not (e.multi and i == #stmt.exprs and n > i) then
            values[i] = eval(e, stmt, scope, before, ctx, var)
          elseif last and last.multi and i >= #stmt.exprs then
            if ctx.reactive or d[#stmt.exprs] then
              values[i] = { t = "bad", pos = stmt.s, msg = "is one of several results of a call, which the browser can't "
                .. "follow. Return a table and read its fields" }
            else
              values[i] = { t = "static", late = late, var = var, pos = stmt.e, at = stmt.s }
            end
            d[i] = d[#stmt.exprs]
          else
            values[i] = { t = "lit", none = true }
          end
        end
        for i = 1, n do
          if stmt.k == "local" then
            local var = stmt.vars[i]
            if var.mutated then
              if not var.top then
                raise("An event handler changes '" .. var.name .. "', so it is state, and state has to be declared at the top "
                  .. "level of the component: move `local " .. var.name .. "` above, out of the if, loop or block", stmt.s)
              end
              if late then state_error(var, stmt, "it is declared after a return that depends on state, which can skip it") end
              local e = stmt.exprs[i]
              if e and #e.sink.jsx > 0 and (e.jsx or not e.tbl) then
                raise("An event handler changes '" .. var.name .. "', so it is state, and state can't hold markup. Keep what "
                  .. "decides it in state, and choose the markup with `if` or and/or", stmt.s)
              end
              if scope0[var.name] then
                raise("state() variable '" .. var.name .. "' collides with component parameter", stmt.s)
              end
              if A.state_names[var.name] then raise("Duplicate reactive state variable '" .. var.name .. "'", stmt.s) end
              A.state_names[var.name] = "state"
              var.kind = "state"
              A.states[#A.states + 1] = { name = var.name }
              vals = set(vals, var, { t = "state", var = var })
              if n == 1 and e then
                around(e.s, e.e, "__pe:state(" .. q(var.name) .. ", ", ")")
              else
                after(stmt.e, "__pe:state(" .. q(var.name) .. ", " .. var.name .. ");")
              end
            else
              vals = set(vals, var, values[i])
            end
          else
            local t = stmt.targets[i]
            local var = scope[t.name]
            local v = var and vals[var]
            if v and t.simple then
              if v.t == "state" then
                assign_state(var, stmt, d[i], ctx, stmt.e)
              elseif v.t == "run" then
                raise("'" .. var.name .. "' runs a call(): it can't be assigned", stmt.s)
              else
                vals = set(vals, var, values[i])
              end
            elseif v then
              vals = mutate(var, stmt, d[i] or expr_dep({ s = 0, e = math.huge }, { reads = (function()
                local out = {}
                for _, r in ipairs(stmt.lhs.reads) do if r.s ~= t.s then out[#out + 1] = r end end
                return out
              end)() }, scope, before), scope, vals, ctx)
            end
          end
        end
      elseif stmt.k == "localfn" then
        if stmt.arrow then edit(stmt.s, stmt.e, "") end -- (arrow functions exist in the browser only)
        note_markup(stmt.fn, stmt, stmt.inner, vals)
        vals = set(vals, stmt.var, { t = "handler", fn = stmt.fn, scope = stmt.inner, stmt = stmt, late = late })
      elseif stmt.k == "call" then
        local node = stmt.expr
        note_markup(node, stmt, scope, vals)
        local d = expr_dep(node, node.sink, scope, vals)
        local kind = page_call(node)
        vals = closure_writes(node.sink, stmt, scope, vals, ctx, d)
        if kind == "title" then
          local arg = node.args[1]
          local v
          if arg.lit then
            v = { t = "lit", node = arg }
          elseif d or ctx.reactive then
            v = { t = "expr", node = { op = arg.op, a = arg.a, b = arg.b, s = arg.s, e = arg.e, sink = node.sink }, scope = scope, vals = vals, dep = d, pos = stmt.e, at = stmt.s }
          else
            v = { t = "static", late = late, var = TITLE, pos = stmt.e, at = stmt.s, wrap = arg,
              expr = { node = { s = arg.s, e = arg.e, sink = node.sink }, scope = scope, vals = vals } }
          end
          vals = set(vals, TITLE, v)
        elseif kind then
          flow[#flow + 1] = { t = "page", kind = kind, stmt = stmt, scope = scope, vals = vals, dep = d,
            arg = { lit = node.args[1].lit, name = node.args[1].name, s = node.args[1].s, e = node.args[1].e, sink = node.sink } }
        elseif MUTATORS[node.callee or ""] and node.args[1] and node.args[1].name then
          local var = scope[node.args[1].name]
          if var then
            local from = node.args[1].e
            vals = mutate(var, stmt, expr_dep({ s = from + 1, e = node.e }, node.sink, scope, vals), scope, vals, ctx)
          end
        end
      elseif stmt.k == "if" then
        local more
        vals, done, more = exec_if(stmt, vals, ctx, flow)
        narrow(more)
      elseif stmt.k == "do" then
        local more
        vals, done, more = exec_block(stmt.body, vals, ctx, flow)
        narrow(more)
      elseif stmt.k == "loop" then
        vals = exec_loop(stmt, vals, ctx, flow)
      elseif stmt.k == "return" then
        local r = { stmt = stmt, expr = stmt.exprs[1], scope = scope, vals = vals }
        local e = stmt.exprs[1]
        A.returns[#A.returns + 1] = r
        flow[#flow + 1] = { t = "ret", ret = r, stmt = stmt, dep = e ~= nil and expr_dep(e, e.sink, scope, vals) }
        done = true
      elseif stmt.k == "goto" then
        local label
        local function find(l)
          for _, s in ipairs(l) do
            if s.k == "label" and s.label == stmt.label then label = s end
            for _, b in ipairs(s.branches or {}) do find(b.body) end
            if type(s.body) == "table" then find(s.body) end
          end
        end
        find(stmts)
        if label and label.s < stmt.s then
          raise("goto " .. stmt.label .. " goes back, which the browser can't follow: use a loop", stmt.s)
        end
        if ctx.reactive then
          raise("This goto depends on state, and the browser can't follow it. Use if/else", stmt.s)
        end
        jump = { pos = stmt.s, dep = jump and jump.dep }
        flow[#flow + 1] = { t = "goto", stmt = stmt, dep = false }
      end
    end
    return vals, done, reach
  end

  local vals, done = exec_block(stmts, vals0, {}, A.flow)
  A.final, A.done = vals, done
  A.markup_live = markup_live
  return A
end

M.copy = copy
M.merge_names = merge_names
M.str = str
return M
