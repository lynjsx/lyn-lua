-- Per-island SSR state, context, live, call, marker, and root hydration attribute injector.
local Html = require("lyn.runtime.html")
local RawHtml = require("lyn.runtime.raw_html")
local Handler = require("lyn.runtime.handler")
local Context = require("lyn.runtime.context")
local json = require("lyn.util.json")
local str = require("lyn.util.str")

local crypto = require("lyn.util.crypto")

local M = {}
M.__index = M

-- What the browser needs of each component's server values, by its name (compiled: see lyn.compiler.component).
-- { e, t, b, h = { [binding id] = need }, always = need }: the values the code of an element, a text, a block or a
-- handler reads. A need is a list, read in order (see M:collect).
M.needs = {}

-- Marks the bindings with a need in the HTML until wrap() has seen which of them were rendered. Unguessable, so
-- text someone else wrote can't pass for one.
local SEAL = "~" .. crypto.random_hex(12) .. ":"

local id_prefix = "pe-"
local id_counter = 0

function M.reset(prefix)
  id_prefix = prefix or "pe-"
  id_counter = 0
end

local function next_id()
  local cur = id_counter
  id_counter = id_counter + 1
  return id_prefix .. tostring(cur)
end

-- Verify value can safely serialize to JSON for the browser
local function assert_browser_safe(val, depth)
  depth = depth or 0
  if depth > 64 then error("State value exceeds max nesting depth (64)") end
  local t = type(val)
  if val == nil or t == "boolean" or t == "string" or json.is_null(val) then return end
  if t == "number" then
    if val ~= val or val == math.huge or val == -math.huge then
      error("State value cannot contain NaN or Infinity")
    end
    return
  end
  if t == "table" then
    if RawHtml.is_raw(val) or Handler.is_handler(val) then
      error("State value cannot hold RawHtml or Handler objects")
    end
    for k, v in pairs(val) do
      assert_browser_safe(k, depth + 1)
      assert_browser_safe(v, depth + 1)
    end
    return
  end
  error("State value cannot hold Lua type '" .. t .. "' (must be JSON-serializable)")
end

function M.new(component_fqn)
  return setmetatable({
    id = next_id(),
    component = tostring(component_fqn),
    states = {},
    lives = {},
    has_live = false,
    calls_cache = {},
    has_calls_cache = false,
    needs = M.needs[tostring(component_fqn)] or {},
    kept = {},      -- the body's values browser code may read, by name
    leaves = {},    -- functions: expressions the browser gets the value of
    known = {},     -- their values so far: { value }
    reached = {},   -- places in the body that ran
  }, M)
end

function M:state(name, init)
  assert_browser_safe(init)
  self.states[name] = init == nil and json.null or init
  return init
end

function M:context(var_name, key, default)
  local val = Context.get(key, default, self.component, true)
  assert_browser_safe(val)
  self.states[var_name] = val == nil and json.null or val
  return val
end

-- The number events have got to is taken before the first component with live values runs its own code, and is the same
-- for the whole page: a change that comes while a value is being read is after it, and the page hears of it.
function M:begin_live() require("lyn.live.live").page_cursor() end

function M:live(var_name, channel, init, rpc_fn, rpc_args)
  assert_browser_safe(init)
  self.states[var_name] = init == nil and json.null or init
  local cursor = require("lyn.live.live").page_cursor()
  local entry = {
    channel = tostring(channel),
    cursor = cursor,
  }
  if rpc_fn then
    entry.rpc = rpc_fn
    entry.args = json.array(rpc_args or {})
  end
  self.lives[var_name] = entry
  self.has_live = true
  return init
end

function M:live_auto(var_name, loader_fn, rpc_fn, rpc_args)
  local Live = require("lyn.live.live")
  self:begin_live()
  local tables, init = Live.track_reads(loader_fn)
  assert_browser_safe(init)
  self.states[var_name] = init == nil and json.null or init
  local channels = {}
  for _, t in ipairs(tables or {}) do
    if Live.is_watched(t) then
      channels[#channels + 1] = "table:" .. t
    end
  end
  if #channels == 0 then
    for _, t in ipairs(tables or {}) do
      Live.watch(t)
      channels[#channels + 1] = "table:" .. t
    end
  end
  local cursor = Live.page_cursor()
  local entry = {
    channels = json.array(channels),
    cursor = cursor,
  }
  if rpc_fn then
    entry.rpc = rpc_fn
    entry.args = json.array(rpc_args or {})
  end
  self.lives[var_name] = entry
  self.has_live = true
  return init
end

function M:call(var_names, opts)
  opts = opts or {}
  local initial = opts.initial
  local slots = {
    initial,      -- 1: data
    "idle",       -- 2: status
    nil,          -- 3: error
    false,        -- 4: loading
    function() end, -- 5: run (noop during SSR)
    0,            -- 6: progress (0..100)
    nil,          -- 7: error_data (a failed response's data: a 422's { errors = { field = { msg, ... } } })
    0,            -- 8: code (the last response's HTTP status; 0 before the first)
  }
  for idx = 1, 8 do
    local vn = var_names[idx]
    if vn and vn ~= false and idx ~= 5 then
      local val = slots[idx]
      assert_browser_safe(val)
      self.states[vn] = val == nil and json.null or val
    end
  end
  return slots[1], slots[2], slots[3], slots[4], slots[5], slots[6], slots[7], slots[8]
end

-- A value of the body browser code may read; sent only if a need of the island asks for it
function M:keep(key, value)
  self.kept[key] = value
  return value
end

-- The body got to place id
function M:reach(id) self.reached[id] = true end

-- The value of expression id, where the body computes it: not computed again for the browser
function M:when(id, value)
  self.known[id] = { value }
  return value
end

-- The value of expression id for the browser. The body may not have got to it (a branch the state rules out for
-- now), and what that branch takes for granted may not hold: an error is no value.
function M:leaf(id)
  local known = self.known[id]
  if not known then
    local ok, value = pcall(self.leaves[id])
    known = { ok and value or nil }
    if ok and value == false then known[1] = false end
    self.known[id] = known
  end
  return known[1]
end

-- Conditions on the way to a value are formulas over the atoms of the state (`n > 0`), in which the server has filled in
-- its own answers: binary decision diagrams, so that one that can't be true is FALSE. A value is sent when the formula of
-- its way can be true. Every node is kept once: 0 is false, 1 is true, and the others have { atom, low, high }.
local FALSE, TRUE = 0, 1
M.max_nodes = 1000
M.max_steps = 20000
local TOO_BIG = {}

local function formulas()
  local F = { atom = {}, low = {}, high = {}, n = 1, steps = 0, vars = {}, n_vars = 0 }
  local unique, memo = {}, {}

  local function node(atom, low, high)
    if low == high then return low end
    local key = atom .. ":" .. low .. ":" .. high
    local id = unique[key]
    if not id then
      id = F.n + 1
      if id > M.max_nodes then error(TOO_BIG, 0) end
      F.n, unique[key] = id, id
      F.atom[id], F.low[id], F.high[id] = atom, low, high
    end
    return id
  end

  -- f ? g : h
  function F.ite(f, g, h)
    if f == TRUE or g == h then return g elseif f == FALSE then return h end
    if g == TRUE and h == FALSE then return f end
    local key = f .. ":" .. g .. ":" .. h
    local known = memo[key]
    if known then return known end
    F.steps = F.steps + 1
    if F.steps > M.max_steps then error(TOO_BIG, 0) end
    local top = F.atom[f]
    for _, x in ipairs({ g, h }) do if x > 1 and F.atom[x] < top then top = F.atom[x] end end
    local function half(x, side) return (x > 1 and F.atom[x] == top) and F[side][x] or x end
    local result = node(top, F.ite(half(f, "low"), half(g, "low"), half(h, "low")),
      F.ite(half(f, "high"), half(g, "high"), half(h, "high")))
    memo[key] = result
    return result
  end

  -- The atom called key; nil: one of its own
  function F.var(key)
    local atom = key and F.vars[key]
    if not atom then
      atom = F.n_vars + 1
      F.n_vars = atom
      if key then F.vars[key] = atom end
    end
    return node(atom, FALSE, TRUE)
  end
  return F
end

-- For conditions too big for that: true, false, or 2, one that depends on state, without saying how. It rules out less,
-- so it never sends too little.
local function guesses()
  local F = {}
  function F.var() return 2 end
  function F.ite(f, g, h)
    if f == TRUE or g == h then return g elseif f == FALSE then return h end
    return 2
  end
  return F
end

local function all(F, f, g) return F.ite(f, g, FALSE) end
local function no(F, f) return F.ite(f, FALSE, TRUE) end

-- The formula of a condition, and that of the states the body can get past it with. way: the formula of the states in
-- which the browser asks (a part that it can't get to is not looked at).
-- { n = id }: an expression the server decides, sent as $b<id> (its value, where one is needed, is $<id>); { k = answer }:
-- a constant; { d = need, x = atom, e = literal }: one that reads state (that it is true, or that it equals "true",
-- "false" or "nil"); { ["and"] = list }, { ["or"] = list }, { ["not"] = condition }; { q = { c, a, b }, ra, rb }: a if
-- c, else b (ra, rb: whether the branch that sets it got to its end, when it can return before that). One with an id
-- sends its answer, when there is one, as $c<id>. What the browser reads to decide it goes to out.
function M:decide(cond, out, way)
  local F = self.formulas
  if cond.n then
    out["$b" .. cond.n] = true
    return self:leaf(cond.n) and TRUE or FALSE, TRUE
  elseif cond.k ~= nil then
    return cond.k and TRUE or FALSE, TRUE
  elseif cond.d then
    self:collect(cond.d, out, way)
    local f = F.var(cond.x)
    if cond.e and cond.x then
      -- (what equals true is true; what equals false or nil isn't, and it is one of the two)
      if cond.e == "true" then return all(F, f, F.var(cond.x .. "true")), TRUE end
      local is_false = F.var(cond.x .. "false")
      return all(F, no(F, f), cond.e == "false" and is_false or no(F, is_false)), TRUE
    end
    return f, TRUE
  elseif cond["not"] then
    local f, past = self:decide(cond["not"], out, way)
    return no(F, f), past
  end

  local inner = cond.id and {} or out
  local result, past
  if cond.q then
    local c
    c, past = self:decide(cond.q[1], inner, way)
    way = all(F, way, past)
    local function side(i, f, reach)
      local here = all(F, way, f)
      if reach and here ~= FALSE then
        local got, before = self:decide(reach, {}, here)
        local ends = all(F, got, before)
        past = all(F, past, F.ite(f, ends, TRUE))
        here = all(F, here, ends)
      end
      if here == FALSE then return nil end
      local v, after = self:decide(cond.q[i], inner, here)
      past = all(F, past, F.ite(f, after, TRUE))
      return v
    end
    local a, b = side(2, c, cond.ra), side(3, no(F, c), cond.rb)
    if a and b then result = F.ite(c, a, b) else result = a or b or FALSE end
  else
    local any = cond["or"] ~= nil
    result, past = any and FALSE or TRUE, TRUE
    local rest = way -- the states in which the next part is asked
    for _, part in ipairs(cond["or"] or cond["and"]) do
      if rest == FALSE then break end
      local f, after = self:decide(part, inner, rest)
      past = all(F, past, F.ite(rest, after, TRUE))
      rest = all(F, all(F, rest, after), any and no(F, f) or f)
      result = any and F.ite(result, TRUE, f) or all(F, result, f)
    end
  end

  if cond.id then
    local states = all(F, way, past)
    local answer = all(F, states, result) == FALSE and "no" or all(F, states, no(F, result)) == FALSE and "yes" or nil
    -- (asked in more than one place, it has an answer only if that is the same everywhere)
    local asked = self.asked[cond.id]
    if asked == nil then
      self.asked[cond.id] = answer or false
    elseif asked ~= (answer or false) then
      self.asked[cond.id], answer = false, nil
      self.differs = self.differs or asked ~= false
    end
    if answer then
      out["$c" .. cond.id] = answer
    else
      for k, v in pairs(inner) do M.add(out, k, v) end
    end
  end
  return result, past
end

-- One more thing to send; one that is shown in parts of the markup keeps them all
function M.add(out, name, how)
  if type(how) ~= "table" then
    if out[name] == nil then out[name] = how end
    return
  end
  if type(out[name]) ~= "table" then out[name] = {} end
  for part in pairs(how) do out[name][part] = true end
end

-- Adds what a need asks for to out: { [name of a kept value | id of an expression] = true, or the parts it is shown
-- in when it may be markup }, where way, the formula of the states it is read in, can be true. Its items: a name or an
-- id; { h = name or id, part }: one that may be markup; { c, a, b }: a if the condition c, else b; { g, a, b }: the same,
-- for a condition whose own needs are elsewhere; { l = need }: what a function reads, which may run in any later state;
-- { m = place, n = need }: only when the body got there; { i = { { c, f }, ... } }: an if/elseif/else, with what each
-- branch needs; { r = need }: a return, nothing after it counts. Returns the formula of the states that get past it.
function M:collect(need, out, way)
  local F = self.formulas
  for _, item in ipairs(need) do
    if way == FALSE then break end
    if type(item) ~= "table" then
      M.add(out, item, true)
    elseif item.h then
      M.add(out, item.h, { [item.part] = true })
    elseif item.r then
      self:collect(item.r, out, way)
      return FALSE
    elseif item.l then
      self:collect(item.l, out, TRUE)
    elseif item.m then
      if self.reached[item.m] then
        out["$m" .. item.m] = true
        self:collect(item.n, out, way)
      end
    elseif item.c or item.g then
      local f, past = self:decide(item.c or item.g, item.c and out or {}, way)
      local here = all(F, way, past)
      self:collect(item.a, out, all(F, here, f))
      self:collect(item.b, out, all(F, here, no(F, f)))
    else
      local on = FALSE -- the states that get past a branch
      for _, branch in ipairs(item.i) do
        if way == FALSE then break end
        local here = way
        way = FALSE
        if branch.c then
          local f, past = self:decide(branch.c, out, here)
          here = all(F, here, past)
          way = all(F, here, no(F, f))
          here = all(F, here, f)
        end
        on = F.ite(on, TRUE, self:collect(branch.f, out, here))
      end
      way = F.ite(way, TRUE, on)
    end
  end
  return way
end

-- The props the browser gets for the bindings in used ("e3", "b0", ...), and the parts of html it may show that
-- aren't in it (see M:slot)
function M:props_for(used, html)
  local out
  local function collect_all(how)
    out, self.differs = {}, false
    if self.needs.always then
      self.formulas = how()
      self:collect(self.needs.always, out, TRUE)
    end
    for binding in pairs(used) do
      local need = (self.needs[binding:sub(1, 1)] or {})[tonumber(binding:sub(2))]
      if need then
        self.formulas = how()
        self:collect(need, out, TRUE)
      end
    end
    if self.differs then return collect_all(how) end
  end
  self.asked = {}
  local ok, err = pcall(collect_all, formulas)
  if not ok then
    if err ~= TOO_BIG then error(err, 0) end
    self.asked = {}
    collect_all(guesses)
  end
  local props, markup, hidden = {}, nil, {}
  for name, how in pairs(out) do
    local key, v = name, nil
    if type(name) == "number" then
      key, v = "$" .. name, self:leaf(name)
    elseif name:sub(1, 2) == "$m" then
      v = true
    elseif name:find("^%$c%d+$") then
      v = how == "yes"
    elseif name:find("^%$b%d+$") then
      v = self:leaf(tonumber(name:sub(3))) and true or false -- a condition: only its answer
    else
      v = self.kept[name]
    end
    if RawHtml.is_raw(v) then
      if type(how) == "table" then
        markup = markup or { ["#"] = self.id }
        markup[key] = true
        for part in pairs(how) do
          if not html:find(self:slot_mark(part), 1, true) then hidden[#hidden + 1] = self:slot(part, v).html end
        end
      end
    elseif type(v) ~= "function" and not Handler.is_handler(v) and pcall(assert_browser_safe, v) then
      props[key] = v == nil and json.null or v
    end
  end
  if markup then props["$html"] = json.object(markup) end
  table.sort(hidden)
  return props, table.concat(hidden)
end

local function mark(self, kind, id)
  if self.needs[kind] and self.needs[kind][id] then return SEAL .. self.id .. ":" .. kind .. id .. "~" end
  return tostring(id)
end

function M:handler(handler_id)
  return Handler.new(self.id, mark(self, "h", handler_id))
end

-- The data-pe-e of an element whose bindings need values of the server's
function M:el(el_id) return mark(self, "e", el_id) end

function M:text(slot_id, value)
  local rendered = (value == nil or value == false or value == true) and "" or Html.escape(value)
  return RawHtml.new("<!--pe:t:" .. mark(self, "t", slot_id) .. "-->" .. rendered .. "<!--/pe:t:" .. tostring(slot_id) .. "-->")
end

function M:block(slot_id, value)
  local rendered = Html.child(value)
  return RawHtml.new("<!--pe:b:" .. mark(self, "b", slot_id) .. "-->" .. rendered .. "<!--/pe:b:" .. tostring(slot_id) .. "-->")
end

function M:slot_mark(part) return ' data-lyn-slot="' .. Html.escape(self.id .. ":" .. tostring(part)) .. '"' end

-- A value of the server's inside markup the browser renders. Markup (children) keeps its elements there: they are
-- in an element of their own, which __pe.php.lua_slot finds.
function M:slot(part, value)
  if not RawHtml.is_raw(value) then return value end
  return RawHtml.new('<div style="display:contents"' .. self:slot_mark(part) .. ">" .. value.html .. "</div>")
end

-- Inject data-pe-id and data-pe-comp onto a single root HTML tag, or wrap in display:contents div.
local function inject_root_attributes(html, id, comp)
  local trimmed = str.trim(html)
  local attr_str = ' data-pe-id="' .. Html.escape(id) .. '" data-pe-comp="' .. Html.escape(comp) .. '"'
  -- Check if html starts with a standard opening tag (not comment/doctype) and has a single root element
  local tag, open_end = trimmed:match("^<([A-Za-z][A-Za-z0-9%-]*)()")
  if tag then
    -- Find closing '>' of opening tag respecting quotes
    local i = open_end
    local len = #trimmed
    local in_q = nil
    local gt = nil
    while i <= len do
      local ch = trimmed:sub(i, i)
      if in_q then
        if ch == in_q then in_q = nil end
      elseif ch == '"' or ch == "'" then
        in_q = ch
      elseif ch == ">" then
        gt = i
        break
      end
      i = i + 1
    end
    if gt then
      local close_pat = "</" .. tag .. ">"
      if trimmed:sub(-#close_pat):lower() == close_pat:lower() then
        -- Inject right after tag name
        local before = trimmed:sub(1, open_end - 1)
        local after = trimmed:sub(open_end)
        return before .. attr_str .. after
      end
    end
  end
  return "<div" .. attr_str .. ' style="display:contents">' .. html .. "</div>"
end

-- The island's HTML and its data. place: marks the return that ran (see M:reach).
function M:wrap(rendered, place)
  if place then self:reach(place) end
  local used = {}
  local html = Html.child(rendered)
  if next(self.needs) ~= nil then
    html = html:gsub(SEAL .. self.id:gsub("%p", "%%%0") .. ":(%a)(%d+)~", function(kind, id)
      used[kind .. id] = true
      return id
    end)
  end
  local wrapped = inject_root_attributes(html, self.id, self.component)
  local props, hidden = self:props_for(used, html)

  local payload = {
    component = self.component,
    state = json.object(self.states),
    props = json.object(props),
  }
  if self.has_live then
    payload.live = json.object(self.lives)
  end
  if self.has_calls_cache then
    payload.calls = json.object(self.calls_cache)
  end

  local script = '<script type="application/json" data-pe-state="'
    .. Html.escape(self.id) .. '">'
    .. json.encode(payload, { hex_tag = true })
    .. "</script>"

  -- Markup of the server's that only other returns show: in the page, so that handlers and islands in it start
  if hidden ~= "" then hidden = "<div hidden>" .. hidden .. "</div>" end
  return RawHtml.new(wrapped .. script .. hidden)
end

return M
