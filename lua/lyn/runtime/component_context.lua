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

function M:live(var_name, channel, init, rpc_fn, rpc_args)
  assert_browser_safe(init)
  self.states[var_name] = init == nil and json.null or init
  local Live = require("lyn.live.live")
  local cursor = Live.latest_cursor()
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
  local cursor = Live.latest_cursor(channels)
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

-- Whether a condition is true or false whatever the state is: true, false, or nil (it depends on it).
-- { n = id }: an expression the server decides, sent as $b<id> (its value, where one is needed, is $<id>); { k = answer }: a constant; { d = need }: one that reads state;
-- { ["and"] = list }, { ["or"] = list }, { ["not"] = condition }; { q = { c, a, b }, ra, rb }: a if c, else b
-- (ra, rb: whether the branch that sets it got to its end, when it can return before that). One with an id
-- sends its answer, when there is one, as $c<id>. What the browser reads to decide it goes to out, for a part of it
-- that is already decided only the server's answers.
function M:decide(cond, out)
  if cond.n then
    out["$b" .. cond.n] = true
    return self:leaf(cond.n) and true or false
  elseif cond.k ~= nil then
    return cond.k
  elseif cond.d then
    self:collect(cond.d, out)
    return nil
  elseif cond["not"] then
    local v = self:decide(cond["not"], out)
    if v == nil then return nil end
    return not v
  end
  local inner, result = {}, nil
  if cond.q then
    local c = self:decide(cond.q[1], inner)
    if c ~= nil then
      result = self:decide(cond.q[c and 2 or 3], inner)
    else
      -- (nothing asks about a branch that returned before its end)
      local no_a = cond.ra and self:decide(cond.ra, {}) == false
      local no_b = cond.rb and self:decide(cond.rb, {}) == false
      local a, b
      if not no_a then a = self:decide(cond.q[2], inner) end
      if not no_b then b = self:decide(cond.q[3], inner) end
      if no_a then result = b elseif no_b or a == b then result = a end
    end
  else
    local stop = cond["or"] ~= nil -- the value that ends the list
    result = not stop
    for _, part in ipairs(cond["or"] or cond["and"]) do
      local v = self:decide(part, part.n and out or inner)
      if v == stop then
        result = stop
        break
      end
      if v == nil then result = nil end
    end
  end
  if result ~= nil and cond.id then
    out["$c" .. cond.id] = result and "yes" or "no"
    return result
  end
  for k, v in pairs(inner) do
    if result == nil or (type(k) == "string" and k:find("^%$[bc]%d")) then out[k] = v end
  end
  return result
end

-- Adds what a need asks for to out: { [name of a kept value | id of an expression] = true, or the parts it is shown
-- in when it may be markup }. Its items: a name or an id; { h = name or id, part }: one that may be markup; { c, a, b }: a if the condition c,
-- else b; { m = place, n = need }: only when the body got there; { i = { { c, f }, ... } }: an if/elseif/else, with
-- what each branch needs; { r = need }: a return, nothing after it counts. Branches the server rules out add nothing.
-- Returns true when every way through it returns.
function M:collect(need, out)
  for _, item in ipairs(need) do
    if type(item) ~= "table" then
      out[item] = out[item] or true
    elseif item.h then
      if type(out[item.h]) ~= "table" then out[item.h] = {} end
      out[item.h][item.part] = true
    elseif item.r then
      self:collect(item.r, out)
      return true
    elseif item.m then
      if self.reached[item.m] then
        out["$m" .. item.m] = true
        self:collect(item.n, out)
      end
    elseif item.c then
      local v = self:decide(item.c, out)
      if v ~= false then self:collect(item.a, out) end
      if v ~= true then self:collect(item.b, out) end
    else
      local goes_on, decided = false, false
      for _, branch in ipairs(item.i) do
        local v = true
        if branch.c then v = self:decide(branch.c, out) end
        if v ~= false and not self:collect(branch.f, out) then goes_on = true end
        if v == true then
          decided = true
          break
        end
      end
      if decided and not goes_on then return true end
    end
  end
  return false
end

-- The props the browser gets for the bindings in used ("e3", "b0", ...), and the parts of html it may show that
-- aren't in it (see M:slot)
function M:props_for(used, html)
  local out = {}
  if self.needs.always then self:collect(self.needs.always, out) end
  for binding in pairs(used) do
    local need = (self.needs[binding:sub(1, 1)] or {})[tonumber(binding:sub(2))]
    if need then self:collect(need, out) end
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
