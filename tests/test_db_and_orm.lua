-- Exhaustive tests for db/{sqlite_ffi,db,query,schema,migrator,model}.
local T = require("harness")
local Db = require("lyn.db.db")
local Schema = require("lyn.db.schema")
local Migrator = require("lyn.db.migrator")
local Model = require("lyn.db.model")
local fs = require("lyn.util.fs")

T.test("SQLite FFI, Db transactions, nested savepoints, after_commit, query log", function()
  Db.reset()
  Db.connect("sqlite::memory:")
  Db.enable_query_log(true)
  T.ok(Db.is_query_log_enabled())

  Schema.create("items", function(t)
    t:id()
    t:string("name"):unique()
    t:integer("qty"):default(0)
    t:float("price"):default(1.5)
    t:boolean("active"):default(true)
    t:text("notes"):nullable()
    t:json("meta"):nullable()
    t:timestamps()
    t:index({ "active", "qty" })
  end)

  T.ok(Schema.has_table("items"))
  T.ok(#Schema.tables() >= 1)
  T.ok(#Schema.columns("items") >= 8)

  -- Nested savepoints + after_commit firing ONLY on outer commit
  local hook_ran = 0
  Db.transaction(function()
    Db.table("items"):insert({ name = "A", qty = 5 })
    Db.after_commit(function() hook_ran = hook_ran + 1 end)
    -- Inner failing savepoint must roll back only inner write & discard inner hook
    local ok = pcall(function()
      Db.transaction(function()
        Db.table("items"):insert({ name = "B_rolled_back", qty = 1 })
        Db.after_commit(function() hook_ran = hook_ran + 100 end)
        error("inner abort")
      end)
    end)
    T.ok(not ok)
    -- Inner succeeding savepoint promotes hook
    Db.transaction(function()
      Db.table("items"):insert({ name = "C", qty = 10 })
      Db.after_commit(function() hook_ran = hook_ran + 10 end)
    end)
  end)
  T.eq(hook_ran, 11)
  T.eq(Db.table("items"):count(), 2)
  T.ok(Db.table("items"):where("name", "B_rolled_back"):first() == nil)
  T.ok(#Db.query_log() > 0)
  Db.flush_query_log()
  T.eq(#Db.query_log(), 0)

  -- Reject table bindings & bad SQL identifiers
  T.err(function() Db.quote_identifier("bad; DROP TABLE x") end)
  T.err(function() Db.select("SELECT ?", { { bad = true } }) end)
end)

T.test("Query builder all clauses: where, or_where, in, null, between, join, group, paginate, upsert, inc/dec", function()
  Db.reset()
  Db.connect("sqlite::memory:")
  Schema.create("cats", function(t)
    t:id()
    t:string("title")
  end)
  Schema.create("prods", function(t)
    t:id()
    t:integer("cat_id")
    t:string("sku"):unique()
    t:string("name")
    t:integer("stock"):default(0)
    t:string("tag"):nullable()
    t:foreign("cat_id", "cats", "id", "CASCADE")
  end)

  local c1 = Db.table("cats"):insert_get_id({ title = "Tea" })
  local c2 = Db.table("cats"):insert_get_id({ title = "Coffee" })
  Db.table("prods"):insert({
    { cat_id = c1, sku = "T1", name = "Sencha", stock = 10, tag = "green" },
    { cat_id = c1, sku = "T2", name = "Oolong", stock = 25, tag = "roasted" },
    { cat_id = c2, sku = "C1", name = "Espresso", stock = 5, tag = nil },
  })

  T.eq(Db.table("prods"):where("stock", ">", 8):count(), 2)
  T.eq(Db.table("prods"):where_in("sku", { "T1", "C1" }):count(), 2)
  T.eq(Db.table("prods"):where_not_in("sku", { "T1" }):count(), 2)
  T.eq(Db.table("prods"):where_null("tag"):count(), 1)
  T.eq(Db.table("prods"):where_not_null("tag"):count(), 2)
  T.eq(Db.table("prods"):where_between("stock", 6, 20):count(), 1)
  T.eq(Db.table("prods"):where("sku", "T1"):or_where("sku", "C1"):count(), 2)
  T.eq(Db.table("prods"):where(function(q) return q:where("sku", "T1"):or_where("sku", "T2") end):count(), 2)
  T.eq(Db.table("prods"):order_by("stock", "desc"):value("sku"), "T2")
  T.eq(#Db.table("prods"):pluck("sku"), 3)
  T.eq(Db.table("prods"):pluck("stock", "sku").T1, 10)
  T.ok(Db.table("prods"):where("sku", "T1"):exists())

  -- Join + group_by + having + distinct + paginate
  local joined = Db.table("prods"):select("prods.name", "cats.title"):join("cats", "prods.cat_id", "=", "cats.id"):order_by("prods.id", "asc"):get()
  T.eq(joined[1].title, "Tea")
  local grouped = Db.table("prods"):select("cat_id"):group_by("cat_id"):distinct():get()
  T.eq(#grouped, 2)
  local pg = Db.table("prods"):order_by("id", "asc"):paginate(2, 1)
  T.eq(pg.total, 3); T.eq(#pg.items, 2); T.eq(pg.lastPage, 2); T.ok(pg.hasMore)

  -- Increment / Decrement / Upsert / Update / Delete
  Db.table("prods"):where("sku", "T1"):increment("stock", 5)
  T.eq(Db.table("prods"):where("sku", "T1"):value("stock"), 15)
  Db.table("prods"):where("sku", "T1"):decrement("stock", 3)
  T.eq(Db.table("prods"):where("sku", "T1"):value("stock"), 12)
  Db.table("prods"):upsert({ cat_id = c1, sku = "T1", name = "Sencha Gold", stock = 99 }, { "sku" }, { "name", "stock" })
  T.eq(Db.table("prods"):where("sku", "T1"):value("name"), "Sencha Gold")
  Db.table("prods"):where("sku", "C1"):delete()
  T.eq(Db.table("prods"):count(), 2)
end)

T.test("Migrator .lua & .sql (-- down) up, status, and rollback", function()
  Db.reset()
  local dir = fs.mkdtemp("lyn-mig-test")
  Db.connect("sqlite:" .. fs.join(dir, "m.sqlite"))
  local mdir = fs.join(dir, "migrations")
  fs.mkdir_p(mdir)

  fs.write_file(fs.join(mdir, "001_lua.lua"), [[
local Schema = require("lyn.db.schema")
return {
  up = function() Schema.create("t_one", function(t) t:id(); t:string("k") end) end,
  down = function() Schema.drop_if_exists("t_one") end,
}
]])
  fs.write_file(fs.join(mdir, "002_sql.sql"), [[
CREATE TABLE t_two (id INTEGER PRIMARY KEY, v TEXT);
-- down
DROP TABLE IF EXISTS t_two;
]])

  local st0 = Migrator.status(mdir)
  T.eq(#st0, 2); T.eq(st0[1].status, "pending")
  local ran = Migrator.migrate(mdir)
  T.eq(#ran, 2)
  T.ok(Schema.has_table("t_one") and Schema.has_table("t_two"))
  T.eq(#Migrator.migrate(mdir), 0) -- idempotent
  local rolled = Migrator.rollback(mdir)
  T.eq(#rolled, 2)
  T.ok(not Schema.has_table("t_one") and not Schema.has_table("t_two"))
  Db.reset()
  fs.rm_rf(dir)
end)

T.test("ActiveRecord Model ORM: casts, fillable/guarded, hidden, soft deletes, 4 relations, nested eager with(), hooks", function()
  Db.reset()
  Db.connect("sqlite::memory:")
  Schema.create("authors", function(t) t:id(); t:string("name"); t:string("secret"):default("shh"); t:boolean("active"):default(true); t:json("prefs"):nullable(); t:timestamp("deleted_at"):nullable(); t:timestamps() end)
  Schema.create("profiles", function(t) t:id(); t:integer("author_id"); t:string("bio") end)
  Schema.create("posts", function(t) t:id(); t:integer("author_id"); t:string("title") end)
  Schema.create("tags", function(t) t:id(); t:string("label") end)
  Schema.create("post_tags", function(t) t:integer("post_id"); t:integer("tag_id") end)

  local hook_events = {}
  local Tag = Model.define({ table = "tags", fillable = { "label" }, timestamps = false })
  local Profile = Model.define({ table = "profiles", fillable = { "author_id", "bio" }, timestamps = false })
  local Post = Model.define({
    table = "posts",
    fillable = { "author_id", "title" },
    timestamps = false,
    relations = {
      tags = function(self) return self:belongs_to_many(Tag, "post_tags", "post_id", "tag_id") end,
    },
  })
  local Author = Model.define({
    table = "authors",
    fillable = { "name", "active", "prefs" },
    hidden = { "secret" },
    casts = { id = "int", active = "bool", prefs = "json" },
    soft_deletes = true,
    timestamps = true,
    hooks = {
      creating = function() hook_events[#hook_events + 1] = "creating" end,
      created = function() hook_events[#hook_events + 1] = "created" end,
      updating = function() hook_events[#hook_events + 1] = "updating" end,
      deleting = function() hook_events[#hook_events + 1] = "deleting" end,
    },
    relations = {
      profile = function(self) return self:has_one(Profile, "author_id") end,
      posts = function(self) return self:has_many(Post, "author_id") end,
    },
  })
  Post._relations.author = function(self) return self:belongs_to(Author, "author_id") end

  local a = Author.create({ name = "Ada", active = true, prefs = { dark = true }, secret = "IGNORED_BY_FILLABLE" })
  T.eq(a.name, "Ada")
  T.eq(a.active, true)
  T.eq(a.prefs.dark, true)
  T.eq(a:to_table().secret, nil) -- hidden & not fillable
  Profile.create({ author_id = a.id, bio = "First programmer" })
  local p1 = Post.create({ author_id = a.id, title = "Note G" })
  local t1 = Tag.create({ label = "algorithms" })
  Db.table("post_tags"):insert({ post_id = p1.id, tag_id = t1.id })

  -- Batched nested eager loading `with("profile", "posts.tags")`
  local loaded = Author.query():with("profile", "posts.tags"):get()
  T.eq(#loaded, 1)
  T.eq(loaded[1].profile.bio, "First programmer")
  T.eq(loaded[1].posts[1].title, "Note G")
  T.eq(loaded[1].posts[1].tags[1].label, "algorithms")

  -- BelongsTo
  local p_with_a = Post.query():with("author"):find(p1.id)
  T.eq(p_with_a.author.name, "Ada")

  -- Update, soft delete, with_trashed, restore, force_delete
  a.name = "Ada Lovelace"
  a:save()
  T.eq(Author.find(a.id).name, "Ada Lovelace")
  a:delete()
  T.eq(Author.query():count(), 0)
  T.eq(Author.query():with_trashed():count(), 1)
  a:restore()
  T.eq(Author.query():count(), 1)
  a:force_delete()
  T.eq(Author.query():with_trashed():count(), 0)
  T.ok(#hook_events >= 4)
end)
