-- Per-island SSR state, context, live, call, marker, and root hydration attribute injector.
local Html = require("lyn.runtime.html")
local RawHtml = require("lyn.runtime.raw_html")
local Handler = require("lyn.runtime.handler")
local Context = require("lyn.runtime.context")
local json = require("lyn.util.json")
local str = require("lyn.util.str")

local M = {}
M.__index = M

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
    props = {},
    lives = {},
    has_live = false,
    calls_cache = {},
    has_calls_cache = false,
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

function M:set_props(tbl)
  for k, v in pairs(tbl or {}) do
    if type(v) ~= "function" and not RawHtml.is_raw(v) and not Handler.is_handler(v) then
      local ok = pcall(assert_browser_safe, v)
      if ok then
        self.props[k] = v == nil and json.null or v
      end
    end
  end
end

function M:handler(handler_id)
  return Handler.new(self.id, handler_id)
end

function M:text(slot_id, value)
  local rendered = (value == nil or value == false or value == true) and "" or Html.escape(value)
  return RawHtml.new("<!--pe:t:" .. tostring(slot_id) .. "-->" .. rendered .. "<!--/pe:t:" .. tostring(slot_id) .. "-->")
end

function M:block(slot_id, value)
  local rendered = Html.child(value)
  return RawHtml.new("<!--pe:b:" .. tostring(slot_id) .. "-->" .. rendered .. "<!--/pe:b:" .. tostring(slot_id) .. "-->")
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

function M:wrap(rendered)
  local html = Html.child(rendered)
  local wrapped = inject_root_attributes(html, self.id, self.component)

  local payload = {
    component = self.component,
    state = json.object(self.states),
    props = json.object(self.props),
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

  return RawHtml.new(wrapped .. script)
end

return M
