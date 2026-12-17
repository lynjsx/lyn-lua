-- Lexer and statement parser for the Lua code of a .lynl file (its JSX already replaced by __LYN_JSX_n__ names).
-- The analyzer follows a component's body with it: which statements there are, what each expression reads and
-- writes, and where conditions split at `and`/`or`. Offsets are bytes of the parsed text (1-based, inclusive).
--
-- Expressions: { op = "leaf"|"and"|"or"|"not", s, e, a, b, sink, lit, name, tbl, fn, call, path, args, jsx, bool, cmp, differs, solid }
--   sink = { reads = { { name, s, closure, call } }, writes = { { name, s, kind } }, jsx = { { id, s, locals } },
--            groups = { node } (the and/or/not in it, outside functions),
--   page_path = { offsets of Page.path() calls } }: what the whole expression does. Names local to a function inside it are left out.
local M = {}

local KEYWORDS = {}
for w in ([[and break do else elseif end false for function goto if in local nil not or repeat return then true until
  while]]):gmatch("%S+") do KEYWORDS[w] = true end

local OPS = {}
for w in ([[... .. == ~= != <= >= => += -= && || :: //]]):gmatch("%S+") do OPS[w] = true end

-- Tokens: { t = "name"|"kw"|"num"|"str"|"jsx"|"op"|"eof", v, s, e, id }
function M.lex(src)
  local out = {}
  local i, n = 1, #src
  local function add(t, s, e, id)
    out[#out + 1] = { t = t, v = src:sub(s, e), s = s, e = e, id = id }
    i = e + 1
  end
  while true do
    i = src:find("[^ \t\r\n\f\v]", i)
    if not i then break end
    local c = src:sub(i, i)
    if c == "-" and src:sub(i + 1, i + 1) == "-" then
      local eq = src:match("^%[(=*)%[", i + 2)
      if eq then
        local _, e = src:find("]" .. eq .. "]", i + 4 + #eq, true)
        i = (e or n) + 1
      else
        i = src:find("\n", i, true) or (n + 1)
      end
    elseif c:find("[%a_]") then
      local _, e = src:find("^[%w_]*", i)
      local word = src:sub(i, e)
      local id = word:match("^__LYN_JSX_(%d+)__$")
      add(id and "jsx" or (KEYWORDS[word] and "kw" or "name"), i, e, id and tonumber(id))
    elseif c:find("%d") or src:find("^%.%d", i) then
      local _, e = src:find("^0[xX][%x%.]*", i)
      if e then
        local _, e2 = src:find("^[pP][+-]?%d+", e + 1)
        e = e2 or e
      else
        _, e = src:find("^%d*%.?%d*", i)
        local _, e2 = src:find("^[eE][+-]?%d+", e + 1)
        e = e2 or e
      end
      local _, e3 = src:find("^[uUlLiI]+", e + 1)
      add("num", i, e3 or e)
    elseif c == '"' or c == "'" then
      local j = i + 1
      while true do
        local q = src:find("[\\\n" .. c .. "]", j)
        if not q then j = n break end
        local ch = src:sub(q, q)
        if ch == "\\" then
          if src:sub(q + 1, q + 1) == "z" then
            j = src:find("%S", q + 2) or (n + 1)
          else
            j = q + 2
          end
        elseif ch == "\n" then j = q - 1 break -- unfinished: Lua reports it
        else j = q break end
      end
      add("str", i, math.min(j, n))
    elseif c == "[" and src:find("^%[=*%[", i) then
      local eq = src:match("^%[(=*)%[", i)
      local _, e = src:find("]" .. eq .. "]", i + 2 + #eq, true)
      add("str", i, e or n)
    else
      local three, two = src:sub(i, i + 2), src:sub(i, i + 1)
      add("op", i, OPS[three] and i + 2 or (OPS[two] and i + 1 or i))
    end
  end
  out[#out + 1] = { t = "eof", v = "<eof>", s = n + 1, e = n }
  return out
end

-- How many blocks each line of src opens minus how many it closes ({ [line] = delta })
function M.line_depths(src)
  local out, line, at = {}, 1, 1
  for _, tok in ipairs(M.lex(src)) do
    while true do
      local nl = src:find("\n", at, true)
      if not nl or nl >= tok.s then break end
      line, at = line + 1, nl + 1
    end
    if tok.t == "kw" then
      local v = tok.v
      -- (`for` and `while` open their block with `do`)
      local d = (v == "function" or v == "if" or v == "do" or v == "repeat") and 1 or ((v == "end" or v == "until") and -1 or 0)
      out[line] = (out[line] or 0) + d
    end
  end
  return out
end

-- ---------------------------------------------------------------------------------------------------------------

local P = {}
P.__index = P

local function new_sink() return { reads = {}, writes = {}, jsx = {}, groups = {} } end

local function parser(src)
  return setmetatable({ src = src, toks = M.lex(src), i = 1, scopes = {}, fns = 0, sink = new_sink() }, P)
end

function P:peek(k) return self.toks[self.i + (k or 0)] or self.toks[#self.toks] end
function P:is(v, k)
  local t = self:peek(k)
  return t.v == v and (t.t == "op" or t.t == "kw")
end
function P:next() local t = self:peek(); if t.t ~= "eof" then self.i = self.i + 1 end return t end
function P:accept(v) if self:is(v) then return self:next() end end
function P:fail(t)
  t = t or self:peek()
  error({ syntax = true, pos = t.s, msg = "unexpected symbol near '" .. t.v .. "'" }, 0)
end
function P:expect(v) return self:accept(v) or self:fail() end
function P:name() if self:peek().t ~= "name" then self:fail() end return self:next() end
function P:last() return self.toks[self.i - 1] end

-- Names local to a function inside the expression (a component's own locals are the analyzer's)
function P:declare(name) if self.fns > 0 then self.scopes[#self.scopes][name] = true end end
function P:push() self.scopes[#self.scopes + 1] = {} end
function P:pop() self.scopes[#self.scopes] = nil end
function P:own(name)
  for k = #self.scopes, 1, -1 do if self.scopes[k][name] then return true end end
  return false
end
function P:read(tok, call)
  if not self:own(tok.v) then
    local r = self.sink.reads
    r[#r + 1] = { name = tok.v, s = tok.s, closure = self.fns > 0, call = call }
  end
end
function P:write(tok, kind)
  if not self:own(tok.v) then
    local w = self.sink.writes
    w[#w + 1] = { name = tok.v, s = tok.s, kind = kind, closure = self.fns > 0 }
  end
end
function P:markup(tok)
  local locals
  if #self.scopes > 0 then
    locals = {}
    for _, sc in ipairs(self.scopes) do for k in pairs(sc) do locals[k] = true end end
  end
  self.sink.jsx[#self.sink.jsx + 1] = { id = tok.id, s = tok.s, locals = locals }
end

local function leaf(s, e) return { op = "leaf", s = s, e = e } end

function P:fn_body(params_tok)
  local s = params_tok.s
  self:expect("(")
  self.fns = self.fns + 1
  self:push()
  while not self:accept(")") do
    if self:accept("...") then self:expect(")") break end
    self:declare(self:name().v)
    if not self:is(")") then self:expect(",") end
  end
  self:block({ ["end"] = true })
  self:expect("end")
  self:pop()
  self.fns = self.fns - 1
  local n = leaf(s, self:last().e)
  n.fn = true
  return n
end

function P:arrow()
  local t = self:peek()
  local names, k
  if t.t == "name" and self:is("=>", 1) then
    names, k = { t.v }, 2
  elseif self:is("(") then
    names, k = {}, 1
    while true do
      local p = self:peek(k)
      if p.t == "name" then names[#names + 1] = p.v
      elseif not (p.t == "op" and p.v == ",") then break end
      k = k + 1
    end
    if not (self:is(")", k) and self:is("=>", k + 1)) then return nil end
    k = k + 2
  else
    return nil
  end
  self.i = self.i + k
  self.fns = self.fns + 1
  self:push()
  for _, n in ipairs(names) do self:declare(n) end
  if self:accept("{") then
    while not self:accept("}") do
      self:statement()
      self:accept(";")
    end
  else
    self:statement()
  end
  self:pop()
  self.fns = self.fns - 1
  local n = leaf(t.s, self:last().e)
  n.fn, n.arrow = true, true
  return n
end

function P:table()
  local s = self:expect("{").s
  while not self:accept("}") do
    if self:is("[") then
      self:next(); self:expr(); self:expect("]"); self:expect("="); self:expr()
    elseif self:peek().t == "name" and self:is("=", 1) then
      self:next(); self:next(); self:expr()
    else
      self:expr()
    end
    if not (self:accept(",") or self:accept(";")) then self:expect("}") break end
  end
  local n = leaf(s, self:last().e)
  n.tbl = true
  return n
end

function P:args()
  if self:peek().t == "str" then
    local t = self:next()
    return { { op = "leaf", s = t.s, e = t.e, lit = true } }
  elseif self:is("{") then
    return { self:table() }
  end
  self:expect("(")
  local out = {}
  if self:accept(")") then return out end
  repeat out[#out + 1] = self:expr() until not self:accept(",")
  self:expect(")")
  return out
end

function P:is_args(k) local t = self:peek(k) return t.t == "str" or (t.t == "op" and (t.v == "(" or t.v == "{")) end

function P:postfix()
  local t = self:peek()
  local n = self:arrow()
  if n then return n end
  if t.t == "num" or t.t == "str" or self:is("nil") or self:is("true") or self:is("false") then
    self:next()
    n = leaf(t.s, t.e)
    n.lit = true
  elseif self:is("...") then
    self:next()
    n = leaf(t.s, t.e)
    n.multi = true
  elseif t.t == "jsx" then
    self:next()
    self:markup(t)
    n = leaf(t.s, t.e)
    n.jsx = t.id
  elseif self:is("function") then
    self:next()
    n = self:fn_body(self:peek())
    n.s = t.s
  elseif self:is("{") then
    n = self:table()
  elseif self:is("(") then
    self:next()
    n = self:expr()
    self:expect(")")
    -- (the same expression, with its parentheses; only its first result)
    n.s, n.e, n.multi, n.paren = t.s, self:last().e, nil, true
  elseif t.t == "name" then
    self:next()
    self:read(t, self:is_args() or self:is(":") and self:peek(1).t == "name" or false)
    n = leaf(t.s, t.e)
    n.name, n.path = t.v, t.v
  else
    self:fail()
  end
  local path = n.path
  local base = n
  while true do
    if self:is(".") and self:peek(1).t == "name" then
      self:next()
      local field = self:next().v
      path = path and (path .. "." .. field)
      n = leaf(t.s, self:last().e)
      n.path, n.field = path, true
    elseif self:is("[") then
      self:next(); self:expr(); self:expect("]")
      path = nil
      n = leaf(t.s, self:last().e)
      n.field = true
    elseif self:is(":") and self:peek(1).t == "name" and self:is_args(2) then
      self:next(); self:next()
      local args = self:args()
      n = leaf(t.s, self:last().e)
      n.call, n.args, n.multi = true, args, true
      path = nil
    elseif self:is_args() and not (base.lit or base.tbl or base.fn and not base.paren or base.jsx) then
      if path == "Page.path" then
        self.sink.page_path = self.sink.page_path or {}
        table.insert(self.sink.page_path, t.s)
      end
      local callee = path
      base.called = base == n
      local args = self:args()
      n = leaf(t.s, self:last().e)
      n.call, n.callee, n.args, n.multi = true, callee, args, true
      path = nil
    else
      break
    end
  end
  n.base = n ~= base and base.name or nil
  return n
end

function P:unary()
  local t = self:peek()
  if self:is("not") or self:is("!") then
    self:next()
    local a = self:unary()
    return { op = "not", a = a, s = t.s, e = a.e }
  elseif self:is("-") or self:is("#") then
    self:next()
    local a = self:unary()
    local n = leaf(t.s, a.e)
    n.lit, n.solid = t.v == "-" and a.lit or nil, true
    return n
  end
  return self:postfix()
end

local BINARY, COMPARE = {}, {}
for w in ([[+ - * / // % ^ ..]]):gmatch("%S+") do BINARY[w] = true end
for w in ([[== ~= != < > <= >=]]):gmatch("%S+") do COMPARE[w] = true end
local PLAIN = { ["true"] = true, ["false"] = true, ["nil"] = true }

function P:arithmetic()
  local n = self:unary()
  while self:peek().t == "op" and BINARY[self:peek().v] do
    self:next()
    n = leaf(n.s, self:unary().e)
    n.solid = true -- (a string or a number: never nil or false)
  end
  return n
end

-- A comparison is a leaf too. bool: it is true or false, nothing else; cmp = { x, lit, neg }: x == lit (neg: ~=),
-- where lit is "true", "false" or "nil".
-- differs: the right side of a ~= b.
function P:operand()
  local n = self:arithmetic()
  while self:peek().t == "op" and COMPARE[self:peek().v] do
    local op = self:next().v
    local a, b = n, self:arithmetic()
    n = leaf(a.s, b.e)
    n.bool = true
    n.differs = op ~= "==" and (op == "~=" or op == "!=") and b or nil
    if op == "==" or op == "~=" or op == "!=" then
      local function plain(x)
        local code = x.lit and self.src:sub(x.s, x.e):gsub("[()%s]", "")
        return PLAIN[code] and code
      end
      if plain(b) then
        n.cmp = { x = a, lit = plain(b), neg = op ~= "==" }
      elseif plain(a) then
        n.cmp = { x = b, lit = plain(a), neg = op ~= "==" }
      end
    end
  end
  return n
end

function P:logic(word, op, sub)
  local n = sub(self)
  while self:accept(word) or self:accept(op) do
    local b = sub(self)
    n = { op = word, a = n, b = b, s = n.s, e = b.e }
  end
  return n
end

function P:expr()
  local n = self:logic("or", "||", function(p) return p:logic("and", "&&", P.operand) end)
  if self:accept("?") then
    self:expr()
    self:expect(":")
    n = leaf(n.s, self:expr().e)
  elseif n.op ~= "leaf" and self.fns == 0 then
    self.sink.groups[#self.sink.groups + 1] = n
  end
  return n
end

-- An expression with a sink of its own
function P:own_expr()
  local outer = self.sink
  if self.fns > 0 then return self:expr() end
  self.sink = new_sink()
  local n = self:expr()
  n.sink = self.sink
  self.sink = outer
  return n
end

function P:expr_list()
  local out = {}
  repeat out[#out + 1] = self:own_expr() until not self:accept(",")
  return out
end

function P:block(stop)
  local out = {}
  if self.fns > 0 then self:push() end
  while true do
    local t = self:peek()
    if t.t == "eof" or (t.t == "kw" and stop[t.v]) then break end
    if not self:accept(";") then out[#out + 1] = self:statement() end
  end
  if self.fns > 0 then self:pop() end
  return out
end

local BRANCH_END = { ["elseif"] = true, ["else"] = true, ["end"] = true }
local BLOCK_END = { ["end"] = true }

function P:statement()
  local t = self:peek()
  local s = t.s
  local function done(n) n.s, n.e = s, self:last().e return n end

  if self:accept("local") then
    if self:accept("function") then
      local name = self:name()
      self:declare(name.v)
      local outer = self.sink
      if self.fns == 0 then self.sink = new_sink() end
      local fn = self:fn_body(self:peek())
      if self.fns == 0 then fn.sink = self.sink end
      self.sink = outer
      return done({ k = "localfn", name = name.v, fn = fn, prefix = "function" })
    end
    local names = {}
    repeat
      names[#names + 1] = self:name()
      if self:accept("<") then self:name(); self:expect(">") end
    until not self:accept(",")
    local exprs = self:accept("=") and self:expr_list() or {}
    for _, nm in ipairs(names) do self:declare(nm.v) end
    if #names == 1 and #exprs == 1 and exprs[1].fn and not exprs[1].paren then
      return done({ k = "localfn", name = names[1].v, fn = exprs[1], prefix = "", arrow = exprs[1].arrow })
    end
    return done({ k = "local", names = names, exprs = exprs })
  elseif self:accept("if") then
    local branches = {}
    local cond = self:own_expr()
    local from = self:expect("then").e + 1
    branches[1] = { cond = cond, body = self:block(BRANCH_END), from = from }
    while true do
      branches[#branches].to = self:peek().s - 1
      if self:accept("elseif") then
        cond = self:own_expr()
        from = self:expect("then").e + 1
        branches[#branches + 1] = { cond = cond, body = self:block(BRANCH_END), from = from }
      elseif self:is("else") then
        from = self:next().e + 1
        branches[#branches + 1] = { body = self:block(BLOCK_END), from = from, to = self:peek().s - 1 }
        self:expect("end")
        break
      else
        self:expect("end")
        break
      end
    end
    return done({ k = "if", branches = branches })
  elseif self:accept("do") then
    local body = self:block(BLOCK_END)
    self:expect("end")
    return done({ k = "do", body = body })
  elseif self:accept("while") then
    local cond = self:own_expr()
    self:expect("do")
    local body = self:block(BLOCK_END)
    self:expect("end")
    return done({ k = "loop", head = { cond }, vars = {}, body = body })
  elseif self:accept("repeat") then
    if self.fns > 0 then self:push() end
    local body = {}
    while not self:is("until") do
      if self:peek().t == "eof" then self:fail() end
      if not self:accept(";") then body[#body + 1] = self:statement() end
    end
    self:next()
    local cond = self:own_expr()
    if self.fns > 0 then self:pop() end
    return done({ k = "loop", head = {}, vars = {}, body = body, tail = cond })
  elseif self:accept("for") then
    local vars = { self:name().v }
    while self:accept(",") do vars[#vars + 1] = self:name().v end
    if not self:accept("=") then self:expect("in") end
    local head = self:expr_list()
    self:expect("do")
    if self.fns > 0 then self:push() for _, v in ipairs(vars) do self:declare(v) end end
    local body = self:block(BLOCK_END)
    if self.fns > 0 then self:pop() end
    self:expect("end")
    return done({ k = "loop", head = head, vars = vars, body = body })
  elseif self:accept("return") then
    local nt = self:peek()
    local empty = nt.t == "eof" or (nt.t == "op" and (nt.v == ";" or nt.v == "}"))
      or (nt.t == "kw" and (nt.v == "end" or nt.v == "else" or nt.v == "elseif" or nt.v == "until"))
    return done({ k = "return", exprs = empty and {} or self:expr_list() })
  elseif self:accept("break") then
    return done({ k = "break" })
  elseif self:accept("goto") then
    return done({ k = "goto", label = self:name().v })
  elseif self:accept("::") then
    local label = self:name().v
    self:expect("::")
    return done({ k = "label", label = label })
  elseif self:is("function") then
    self:next()
    local name = self:name()
    self:write(name, "=")
    while self:accept(".") or self:accept(":") do self:name() end
    local outer = self.sink
    if self.fns == 0 then self.sink = new_sink() end
    local fn = self:fn_body(self:peek())
    fn.sink = self.fns == 0 and self.sink or nil
    self.sink = outer
    return done({ k = "call", expr = fn })
  end

  -- An assignment (a = 1; t.k, t[i] = x, y; a += 1) or a call
  local outer = self.sink
  if self.fns == 0 then self.sink = new_sink() end
  local targets, reads = {}, #self.sink.reads
  local first = self:peek()
  local n = self:expr()
  -- (`+=` is for event handlers, which run in the browser: on the server it isn't Lua)
  if self:is("=") or self:is(",") or (self.fns > 0 and (self:is("+=") or self:is("-="))) then
    local function target(node, tok, compound)
      if not (node.name or (node.field and node.base and not node.paren)) then self:fail(tok) end
      local nm = node.name or node.base
      targets[#targets + 1] = { name = nm, simple = node.name ~= nil, s = node.s, e = node.e }
      self:write({ v = nm, s = tok.s }, node.name and "=" or "index")
      -- `x = 1` doesn't read x
      if node.name and not compound then
        for k = #self.sink.reads, reads + 1, -1 do
          if self.sink.reads[k].s == tok.s then table.remove(self.sink.reads, k) end
        end
      end
    end
    target(n, first, self:is("+=") or self:is("-="))
    while self:accept(",") do
      local tok = self:peek()
      target(self:postfix(), tok)
    end
    local op = self:next().v
    if op ~= "=" and op ~= "+=" and op ~= "-=" then self:fail(self:last()) end
    local lhs = self.sink
    local exprs = self:expr_list()
    self.sink = outer
    return done({ k = "assign", targets = targets, exprs = exprs, op = op, lhs = lhs })
  end
  if self.fns == 0 then n.sink = self.sink end
  self.sink = outer
  return done({ k = "call", expr = n })
end

-- The statements of a function body. Returns nil and { pos, msg } when it isn't Lua.
function M.parse_body(src)
  local p = parser(src)
  local ok, res = pcall(function()
    local body = p:block({})
    if p:peek().t ~= "eof" then p:fail() end
    return body
  end)
  if ok then return res, nil, p.toks end
  if type(res) == "table" and res.syntax then return nil, res, p.toks end
  error(res, 0)
end

-- An expression on its own (the code in {...}), or nil when it can't be read
function M.parse_expr(src)
  local p = parser(src)
  local ok, res = pcall(function()
    local n = p:own_expr()
    if p:peek().t ~= "eof" then p:fail() end
    return n
  end)
  if ok then return res, p.toks end
  if type(res) == "table" and res.syntax then return nil end
  error(res, 0)
end

return M
