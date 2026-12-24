-- update, increment, decrement and delete refuse what they would leave out: limit, offset, join, group_by.
local T = require("harness")
local Db = require("lyn.db.db")
local Schema = require("lyn.db.schema")
local Model = require("lyn.db.model")

local Row
local function open_rows()
  Db.reset()
  Db.connect("sqlite::memory:")
  Schema.create("bulk_rows", function(t)
    t:id()
    t:string("kind")
    t:integer("n"):default(1)
    t:text("deleted_at"):nullable()
  end)
  for _, kind in ipairs({ "a", "a", "a", "b" }) do Db.table("bulk_rows"):insert({ kind = kind }) end
  Row = Model.define("BulkRow", { table = "bulk_rows", fillable = { "kind", "n" }, timestamps = false, soft_deletes = true })
end

local function rows() return Db.table("bulk_rows"):where("kind", "a") end

local function refused(method, part, write)
  T.err(write, method .. "() can't follow " .. part .. "()", method .. " after " .. part)
  T.eq(rows():where("n", 1):where_null("deleted_at"):count(), 3, method .. " after " .. part .. " changed nothing")
end

T.test("a write after limit, offset, join or group_by is refused and changes nothing", function()
  open_rows()
  local parts = {
    limit = function(q) return q:limit(1) end,
    offset = function(q) return q:offset(1) end,
    join = function(q) return q:join("bulk_rows", "bulk_rows.id", "=", "bulk_rows.id") end,
    group_by = function(q) return q:group_by("kind") end,
  }
  local writes = {
    update = function(q) return q:update({ n = 9 }) end,
    increment = function(q) return q:increment("n") end,
    decrement = function(q) return q:decrement("n") end,
    delete = function(q) return q:delete() end,
  }
  for part, add in pairs(parts) do
    for method, write in pairs(writes) do refused(method, part, function() write(add(rows())) end) end
  end
  refused("delete", "limit", function() Db.table("bulk_rows"):limit(0):delete() end)
  for _, part in ipairs({ "limit", "offset" }) do
    local function q() return parts[part](Row.where("kind", "a")) end
    refused("update", part, function() q():update({ n = 9 }) end)
    refused("update", part, function() q():delete() end) -- sets deleted_at
    refused("delete", part, function() q():force_delete() end)
  end
end)

T.test("a write with where conditions alone works as before", function()
  open_rows()
  T.eq(rows():order_by("id"):update({ n = 5 }), 3)
  T.eq(rows():increment("n", 2), 3)
  T.eq(rows():decrement("n"), 3)
  T.eq(rows():where("n", 6):count(), 3)
  T.eq(Db.table("bulk_rows"):where_in("id", rows():order_by("id"):limit(1):pluck("id")):delete(), 1, "the way the error names")
  T.eq(rows():count(), 2)
  T.eq(Row.where("kind", "a"):delete(), 2, "a soft delete")
  T.eq(rows():where_not_null("deleted_at"):count(), 2)
  Db.reset()
end)

T.test("emptying the trash deletes only the rows in it", function()
  open_rows()
  T.eq(Row.where("kind", "a"):limit(1):get()[1]:delete() ~= nil, true)
  T.eq(Row.only_trashed():force_delete(), 1)
  T.eq(Db.table("bulk_rows"):count(), 3, "the others stay")
  T.eq(Row.where("kind", "a"):force_delete(), 2, "without only_trashed: in the trash or not")
  -- An OR stays inside the scope: "a OR b AND deleted_at IS NOT NULL" would take rows that aren't in the trash
  Db.table("bulk_rows"):insert({ kind = "c" })
  Db.table("bulk_rows"):insert({ kind = "d", deleted_at = "2026-01-01 00:00:00" })
  local function either(q) return q:where("kind", "c"):or_where("kind", "d") end
  T.eq(either(Row.query()):count(), 1, "the deleted row stays out of an OR")
  T.eq(either(Row.only_trashed()):force_delete(), 1)
  T.eq(Db.table("bulk_rows"):where("kind", "c"):count(), 1, "the one that isn't in the trash is still there")
  Db.reset()
end)
