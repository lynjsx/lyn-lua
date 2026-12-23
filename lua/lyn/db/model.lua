-- ActiveRecord ORM Model, ModelQuery & Relations (has_one, has_many, belongs_to, belongs_to_many,
-- batched N+1-free eager loading with("a.b"), casts, hidden, fail-closed fillable/guarded, soft deletes, hooks).
local Db = require("lyn.db.db")
local RpcError = require("lyn.runtime.rpc_error")
local json = require("lyn.util.json")
local str = require("lyn.util.str")

local M = {}

-- Cast value according to declared column type
local function cast_value(val, ctype)
  if val == nil or json.is_null(val) then return nil end
  ctype = tostring(ctype or ""):lower()
  if ctype == "int" or ctype == "integer" then
    return math.floor(tonumber(val) or 0)
  elseif ctype == "float" or ctype == "double" or ctype == "real" then
    return tonumber(val) or 0
  elseif ctype == "bool" or ctype == "boolean" then
    if type(val) == "boolean" then return val end
    local low = tostring(val):lower()
    return not (low == "" or low == "0" or low == "false" or low == "off" or low == "no")
  elseif ctype == "string" then
    return tostring(val)
  elseif ctype == "array" or ctype == "json" or ctype == "table" then
    if type(val) == "table" then return val end
    local dec, err = json.decode(tostring(val))
    return (not err and dec) or {}
  end
  return val
end

local function uncast_for_db(val, ctype)
  if val == nil or json.is_null(val) then return val end
  ctype = tostring(ctype or ""):lower()
  if (ctype == "array" or ctype == "json" or ctype == "table") and type(val) == "table" then
    return json.encode(val)
  elseif ctype == "bool" or ctype == "boolean" then
    return val and 1 or 0
  end
  return val
end

local function utc_now()
  return os.date("!%Y-%m-%d %H:%M:%S")
end

-- Relation descriptor
local Relation = {}
Relation.__index = Relation

function Relation.new(kind, parent, related, fk, lk, pivot_table, related_pivot_key)
  return setmetatable({
    is_relation = true,
    kind = kind,
    parent = parent,
    related = related,
    foreign_key = fk,
    local_key = lk,
    pivot_table = pivot_table,
    related_pivot_key = related_pivot_key,
  }, Relation)
end

function Relation:get_results()
  local parent_val = self.parent:get_attribute(self.local_key)
  if parent_val == nil then
    return (self.kind == "has_many" or self.kind == "belongs_to_many") and {} or nil
  end
  if self.kind == "has_one" then
    return self.related.query():where(self.foreign_key, parent_val):first()
  elseif self.kind == "has_many" then
    return self.related.query():where(self.foreign_key, parent_val):get()
  elseif self.kind == "belongs_to" then
    return self.related.query():where(self.local_key, self.parent:get_attribute(self.foreign_key)):first()
  elseif self.kind == "belongs_to_many" then
    local pivot_rows = Db.table(self.pivot_table, self.related._connection):where(self.foreign_key, parent_val):get()
    local ids = {}
    for i, r in ipairs(pivot_rows) do ids[i] = r[self.related_pivot_key] end
    if #ids == 0 then return {} end
    return self.related.query():where_in(self.related._primary_key, ids):get()
  end
end

function Relation:attach(ids, extra)
  assert(self.kind == "belongs_to_many", "attach() requires belongs_to_many relation")
  local list = type(ids) == "table" and ids or { ids }
  local parent_id = self.parent:get_key()
  for _, rid in ipairs(list) do
    local row = str.merge(extra or {}, {
      [self.foreign_key] = parent_id,
      [self.related_pivot_key] = rid,
    })
    Db.table(self.pivot_table, self.related._connection):insert(row)
  end
end

function Relation:detach(ids)
  assert(self.kind == "belongs_to_many", "detach() requires belongs_to_many relation")
  local q = Db.table(self.pivot_table, self.related._connection):where(self.foreign_key, self.parent:get_key())
  if ids ~= nil then
    local list = type(ids) == "table" and ids or { ids }
    q = q:where_in(self.related_pivot_key, list)
  end
  return q:delete()
end

function Relation:sync(ids)
  self:detach()
  if ids and #ids > 0 then self:attach(ids) end
end

local function eager_load_relation(parents, rel_name, nested_spec)
  if #parents == 0 then return end
  local first_rel = parents[1]:get_relation_def(rel_name)
  if not first_rel then error("Unknown relation '" .. rel_name .. "'") end
  local related = first_rel.related

  local loaded_children = {}
  if first_rel.kind == "has_one" or first_rel.kind == "has_many" then
    local keys = {}
    local seen = {}
    for _, p in ipairs(parents) do
      local k = p:get_attribute(first_rel.local_key)
      if k ~= nil and not seen[k] then seen[k] = true; keys[#keys + 1] = k end
    end
    local children = #keys > 0 and related.query():where_in(first_rel.foreign_key, keys):get() or {}
    local grouped = {}
    for _, c in ipairs(children) do
      local fk_v = c:get_attribute(first_rel.foreign_key)
      grouped[fk_v] = grouped[fk_v] or {}
      grouped[fk_v][#grouped[fk_v] + 1] = c
      loaded_children[#loaded_children + 1] = c
    end
    for _, p in ipairs(parents) do
      local k = p:get_attribute(first_rel.local_key)
      local match = grouped[k] or {}
      p:set_relation(rel_name, first_rel.kind == "has_one" and match[1] or match)
    end
  elseif first_rel.kind == "belongs_to" then
    local keys = {}
    local seen = {}
    for _, p in ipairs(parents) do
      local k = p:get_attribute(first_rel.foreign_key)
      if k ~= nil and not seen[k] then seen[k] = true; keys[#keys + 1] = k end
    end
    local targets = #keys > 0 and related.query():where_in(first_rel.local_key, keys):get() or {}
    local by_key = {}
    for _, t in ipairs(targets) do
      by_key[t:get_attribute(first_rel.local_key)] = t
      loaded_children[#loaded_children + 1] = t
    end
    for _, p in ipairs(parents) do
      local k = p:get_attribute(first_rel.foreign_key)
      p:set_relation(rel_name, by_key[k])
    end
  elseif first_rel.kind == "belongs_to_many" then
    local keys = {}
    local seen = {}
    for _, p in ipairs(parents) do
      local k = p:get_attribute(first_rel.local_key)
      if k ~= nil and not seen[k] then seen[k] = true; keys[#keys + 1] = k end
    end
    local pivots = #keys > 0 and Db.table(first_rel.pivot_table, related._connection):where_in(first_rel.foreign_key, keys):get() or {}
    local rids = {}
    local rseen = {}
    for _, pv in ipairs(pivots) do
      local rk = pv[first_rel.related_pivot_key]
      if rk ~= nil and not rseen[rk] then rseen[rk] = true; rids[#rids + 1] = rk end
    end
    local targets = #rids > 0 and related.query():where_in(related._primary_key, rids):get() or {}
    local by_id = {}
    for _, t in ipairs(targets) do
      by_id[t:get_key()] = t
      loaded_children[#loaded_children + 1] = t
    end
    local grouped = {}
    for _, pv in ipairs(pivots) do
      local pk_v = pv[first_rel.foreign_key]
      local target = by_id[pv[first_rel.related_pivot_key]]
      if target then
        grouped[pk_v] = grouped[pk_v] or {}
        grouped[pk_v][#grouped[pk_v] + 1] = target
      end
    end
    for _, p in ipairs(parents) do
      p:set_relation(rel_name, grouped[p:get_attribute(first_rel.local_key)] or {})
    end
  end

  -- Recurse for dot-nested eager loads (e.g. posts.comments)
  if nested_spec and #loaded_children > 0 then
    for sub_rel, sub_nested in pairs(nested_spec) do
      eager_load_relation(loaded_children, sub_rel, sub_nested)
    end
  end
end

-- ModelQuery wrapper around Query
local ModelQuery = {}
ModelQuery.__index = ModelQuery

function ModelQuery.new(model_cls)
  return setmetatable({
    cls = model_cls,
    q = Db.table(model_cls._table, model_cls._connection),
    eager = {},
    trashed_mode = "without", -- "without" | "with" | "only"
  }, ModelQuery)
end

local function clone_mq(self, next_q)
  return setmetatable({
    cls = self.cls,
    q = next_q or self.q,
    eager = str.deep_copy(self.eager),
    trashed_mode = self.trashed_mode,
  }, ModelQuery)
end

local PROXY_METHODS = {
  "select", "distinct", "where", "or_where", "where_in", "where_not_in",
  "where_null", "where_not_null", "order_by", "limit", "offset",
}
for _, mname in ipairs(PROXY_METHODS) do
  ModelQuery[mname] = function(self, ...)
    return clone_mq(self, self.q[mname](self.q, ...))
  end
end

function ModelQuery:latest(col) return self:order_by(col or "created_at", "DESC") end
function ModelQuery:oldest(col) return self:order_by(col or "created_at", "ASC") end

function ModelQuery:with_trashed()
  local mq = clone_mq(self); mq.trashed_mode = "with"; return mq
end

function ModelQuery:only_trashed()
  local mq = clone_mq(self); mq.trashed_mode = "only"; return mq
end

function ModelQuery:with(...)
  local mq = clone_mq(self)
  for i = 1, select("#", ...) do
    local spec = select(i, ...)
    local parts = str.split(tostring(spec), ".")
    local cur = mq.eager
    for _, seg in ipairs(parts) do
      cur[seg] = cur[seg] or {}
      cur = cur[seg]
    end
  end
  return mq
end

function ModelQuery:scoped_q()
  local q = self.q
  if self.cls._soft_deletes then
    if self.trashed_mode == "without" then
      q = q:together():where_null(self.cls._deleted_at)
    elseif self.trashed_mode == "only" then
      q = q:together():where_not_null(self.cls._deleted_at)
    end
  end
  return q
end

function ModelQuery:get()
  local rows = self:scoped_q():get()
  local models = {}
  for i, r in ipairs(rows) do
    models[i] = self.cls.hydrate(r)
  end
  if #models > 0 and next(self.eager) ~= nil then
    for rel_name, nested in pairs(self.eager) do
      eager_load_relation(models, rel_name, nested)
    end
  end
  return models
end

function ModelQuery:first()
  local list = self:limit(1):get()
  return list[1]
end

function ModelQuery:first_or_fail()
  local m = self:first()
  if not m then RpcError.raise(self.cls._name .. " not found", 404) end
  return m
end

function ModelQuery:find(id)
  return self:where(self.cls._primary_key, id):first()
end

function ModelQuery:find_or_fail(id)
  local m = self:find(id)
  if not m then RpcError.raise(self.cls._name .. " #" .. tostring(id) .. " not found", 404) end
  return m
end

function ModelQuery:count(col) return self:scoped_q():count(col) end
function ModelQuery:exists() return self:scoped_q():exists() end
function ModelQuery:value(col) return self:scoped_q():value(col) end
function ModelQuery:pluck(col, key_col) return self:scoped_q():pluck(col, key_col) end

function ModelQuery:paginate(per_page, page)
  local p = self:scoped_q():paginate(per_page, page)
  local models = {}
  for i, r in ipairs(p.items) do models[i] = self.cls.hydrate(r) end
  p.items = models
  return p
end

function ModelQuery:update(data) return self:scoped_q():update(data) end

function ModelQuery:delete()
  if self.cls._soft_deletes then
    return self:scoped_q():update({ [self.cls._deleted_at] = utc_now() })
  end
  return self:scoped_q():delete()
end

-- In the trash or not; after only_trashed() only the rows in the trash
function ModelQuery:force_delete()
  return (self.trashed_mode == "only" and self:scoped_q() or self.q):delete()
end

-- Define a new Model class
function M.define(name, opts)
  if type(name) == "table" and opts == nil then
    opts = name
    name = opts.name or str.pascal_case(opts.table or "Model")
  end
  opts = opts or {}
  local cls = {
    _name = name,
    _table = opts.table or str.pluralize(str.snake_case(name)),
    _primary_key = opts.primary_key or "id",
    _connection = opts.connection or "default",
    _fillable = opts.fillable or {},
    _guarded = opts.guarded or { "*" },
    _hidden = opts.hidden or {},
    _casts = opts.casts or {},
    _timestamps = opts.timestamps ~= false,
    _soft_deletes = opts.soft_deletes == true,
    _deleted_at = opts.deleted_at or "deleted_at",
    _relations = opts.relations or {},
    _hooks = opts.hooks or {},
  }

  -- H-21: fillable/guarded names and input keys are compared trimmed, unquoted and case-folded (SQLite column names
  -- are case-insensitive, so "IS_ADMIN" would otherwise slip past guarded = { "is_admin" }).
  local function norm_key(k)
    return (tostring(k):gsub('^%s*["`%[]?', ""):gsub('["`%]]?%s*$', ""):lower())
  end
  local fillable_set = {}
  for _, k in ipairs(cls._fillable) do fillable_set[norm_key(k)] = true end
  local hidden_set = {}
  for _, k in ipairs(cls._hidden) do hidden_set[k] = true end
  local guarded_all = false
  local guarded_set = {}
  for _, k in ipairs(cls._guarded) do
    if k == "*" then guarded_all = true else guarded_set[norm_key(k)] = true end
  end

  local methods = {}

  function methods:is_fillable(key)
    if type(key) ~= "string" or not key:match("^[A-Za-z_][A-Za-z0-9_]*$") then return false end
    local nk = norm_key(key)
    if fillable_set[nk] then return true end
    if guarded_all or guarded_set[nk] then return false end
    return #cls._fillable == 0
  end

  function methods:is_totally_guarded()
    return guarded_all and #cls._fillable == 0
  end

  function methods:fill(attrs)
    if next(attrs or {}) ~= nil and self:is_totally_guarded() then
      error("Model '" .. cls._name .. "' is totally guarded — define fillable columns to allow mass assignment")
    end
    for k, v in pairs(attrs or {}) do
      if self:is_fillable(k) then
        self:set_attribute(k, v)
      end
    end
    return self
  end

  function methods:set_attribute(k, v)
    self._attributes[k] = cast_value(v, cls._casts[k])
    return self
  end

  function methods:get_attribute(k)
    return self._attributes[k]
  end

  function methods:get_key()
    return self._attributes[cls._primary_key]
  end

  function methods:exists()
    return self._exists == true
  end

  function methods:trashed()
    return cls._soft_deletes and self._attributes[cls._deleted_at] ~= nil
  end

  function methods:get_dirty()
    local dirty = {}
    for k, v in pairs(self._attributes) do
      if self._original[k] ~= v then
        dirty[k] = v
      end
    end
    for k in pairs(self._original) do
      if self._attributes[k] == nil then dirty[k] = json.null end -- (set to nil: saved as NULL)
    end
    return dirty
  end

  function methods:is_dirty(attr)
    local d = self:get_dirty()
    if attr then return d[attr] ~= nil end
    return next(d) ~= nil
  end

  function methods:get_original(key)
    if key then return self._original[key] end
    return str.deep_copy(self._original)
  end

  function methods:set_relation(rel_name, val)
    self._loaded_relations[rel_name] = val
    return self
  end

  function methods:relation_loaded(rel_name)
    return self._loaded_relations[rel_name] ~= nil
  end

  function methods:get_relation_def(rel_name)
    local def = cls._relations[rel_name]
    if type(def) == "function" then return def(self) end
    return nil
  end

  function methods:has_one(related, fk, lk)
    return Relation.new("has_one", self, related, fk or (str.snake_case(cls._name) .. "_id"), lk or cls._primary_key)
  end

  function methods:has_many(related, fk, lk)
    return Relation.new("has_many", self, related, fk or (str.snake_case(cls._name) .. "_id"), lk or cls._primary_key)
  end

  function methods:belongs_to(related, fk, owner_key)
    return Relation.new("belongs_to", self, related, fk or (str.snake_case(related._name) .. "_id"), owner_key or related._primary_key)
  end

  function methods:belongs_to_many(related, pivot_table, fk, rpk)
    local names = { str.snake_case(cls._name), str.snake_case(related._name) }
    table.sort(names)
    return Relation.new(
      "belongs_to_many", self, related,
      fk or (str.snake_case(cls._name) .. "_id"),
      cls._primary_key,
      pivot_table or (names[1] .. "_" .. names[2]),
      rpk or (str.snake_case(related._name) .. "_id")
    )
  end

  function methods:save()
    local now = utc_now()
    if self._exists then
      if cls._hooks.updating then cls._hooks.updating(self) end
      local dirty = self:get_dirty()
      if next(dirty) == nil then return true end
      if cls._timestamps then
        dirty.updated_at = now
        self._attributes.updated_at = now
      end
      local db_vals = {}
      for k, v in pairs(dirty) do db_vals[k] = uncast_for_db(v, cls._casts[k]) end
      Db.table(cls._table, cls._connection):where(cls._primary_key, self:get_key()):update(db_vals)
      self._original = str.deep_copy(self._attributes)
      if cls._hooks.updated then cls._hooks.updated(self) end
      return true
    else
      if cls._hooks.creating then cls._hooks.creating(self) end
      if cls._timestamps then
        if self._attributes.created_at == nil then self._attributes.created_at = now end
        if self._attributes.updated_at == nil then self._attributes.updated_at = now end
      end
      local db_vals = {}
      for k, v in pairs(self._attributes) do db_vals[k] = uncast_for_db(v, cls._casts[k]) end
      local id = Db.table(cls._table, cls._connection):insert_get_id(db_vals)
      if self._attributes[cls._primary_key] == nil then
        self._attributes[cls._primary_key] = id
      end
      self._exists = true
      self._original = str.deep_copy(self._attributes)
      if cls._hooks.created then cls._hooks.created(self) end
      return true
    end
  end

  function methods:update(attrs)
    self:fill(attrs)
    return self:save()
  end

  function methods:delete()
    if not self._exists then return false end
    if cls._hooks.deleting then cls._hooks.deleting(self) end
    if cls._soft_deletes then
      local now = utc_now()
      self._attributes[cls._deleted_at] = now
      Db.table(cls._table, cls._connection):where(cls._primary_key, self:get_key()):update({ [cls._deleted_at] = now })
    else
      Db.table(cls._table, cls._connection):where(cls._primary_key, self:get_key()):delete()
      self._exists = false
    end
    if cls._hooks.deleted then cls._hooks.deleted(self) end
    return true
  end

  function methods:force_delete()
    if not self._exists then return false end
    Db.table(cls._table, cls._connection):where(cls._primary_key, self:get_key()):delete()
    self._exists = false
    return true
  end

  function methods:restore()
    if not cls._soft_deletes then return false end
    self._attributes[cls._deleted_at] = nil
    Db.table(cls._table, cls._connection):where(cls._primary_key, self:get_key()):update({ [cls._deleted_at] = json.null })
    self._original[cls._deleted_at] = nil
    return true
  end

  function methods:refresh()
    local fresh = Db.table(cls._table, cls._connection):find(self:get_key(), cls._primary_key)
    if fresh then
      self._attributes = {}
      for k, v in pairs(fresh) do self._attributes[k] = cast_value(v, cls._casts[k]) end
      self._original = str.deep_copy(self._attributes)
      self._loaded_relations = {}
    end
    return self
  end

  function methods:to_table()
    local out = {}
    for k, v in pairs(self._attributes) do
      if not hidden_set[k] then out[k] = v end
    end
    for rname, rval in pairs(self._loaded_relations) do
      if not hidden_set[rname] then
        if type(rval) == "table" and rval.to_table then
          out[rname] = rval:to_table()
        elseif type(rval) == "table" then
          local arr = {}
          for i, item in ipairs(rval) do
            arr[i] = (type(item) == "table" and item.to_table) and item:to_table() or item
          end
          out[rname] = arr
        else
          out[rname] = rval
        end
      end
    end
    return out
  end

  local inst_mt = {
    __index = function(self, k)
      if methods[k] ~= nil then return methods[k] end
      if self._attributes[k] ~= nil then return self._attributes[k] end
      if self._loaded_relations[k] ~= nil then return self._loaded_relations[k] end
      if cls._relations[k] then
        local rel = cls._relations[k](self)
        local val = rel:get_results()
        self._loaded_relations[k] = val
        return val
      end
      return nil
    end,
    __newindex = function(self, k, v)
      if k:sub(1, 1) == "_" then
        rawset(self, k, v)
      else
        self:set_attribute(k, v)
      end
    end,
  }

  function cls.new(attrs)
    local inst = setmetatable({
      _attributes = {},
      _original = {},
      _loaded_relations = {},
      _exists = false,
      _model = cls,
    }, inst_mt)
    if attrs then inst:fill(attrs) end
    return inst
  end

  function cls.hydrate(row)
    local inst = setmetatable({
      _attributes = {},
      _original = {},
      _loaded_relations = {},
      _exists = true,
      _model = cls,
    }, inst_mt)
    for k, v in pairs(row or {}) do
      inst._attributes[k] = cast_value(v, cls._casts[k])
    end
    inst._original = str.deep_copy(inst._attributes)
    return inst
  end

  function cls.query() return ModelQuery.new(cls) end
  function cls.where(...) return cls.query():where(...) end
  function cls.with(...) return cls.query():with(...) end
  function cls.with_trashed() return cls.query():with_trashed() end
  function cls.only_trashed() return cls.query():only_trashed() end
  function cls.all() return cls.query():get() end
  function cls.find(id) return cls.query():find(id) end
  function cls.find_or_fail(id) return cls.query():find_or_fail(id) end

  function cls.create(attrs)
    local inst = cls.new(attrs)
    inst:save()
    return inst
  end

  function cls.first_or_create(match, extra)
    local q = cls.query()
    for k, v in pairs(match) do q = q:where(k, v) end
    local found = q:first()
    if found then return found end
    local ok, created = pcall(cls.create, str.merge(match, extra))
    if ok then return created end
    return q:first() or error(created, 0)
  end

  function cls.update_or_create(match, values)
    local q = cls.query()
    for k, v in pairs(match) do q = q:where(k, v) end
    local found = q:first()
    if found then
      found:update(values)
      return found
    end
    local ok, created = pcall(cls.create, str.merge(match, values))
    if ok then return created end
    local retry = q:first()
    if retry then retry:update(values); return retry end
    error(created, 0)
  end

  return cls
end

return M
