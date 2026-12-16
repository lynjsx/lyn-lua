-- LynForum Community Discussion bootstrap.
local Db = require("lyn.db.db")
local Schema = require("lyn.db.schema")
local fs = require("lyn.util.fs")

return function(project)
  Db.connect("sqlite:" .. fs.join(project.root, "data", "forum.sqlite"), { wal = true })
  Schema.create("threads", function(t)
    t:id()
    t:string("title")
    t:text("body")
    t:string("author"):default("Anonymous")
    t:string("tag"):default("general")
    t:integer("votes"):default(1)
    t:timestamps()
  end, { if_not_exists = true })

  Schema.create("replies", function(t)
    t:id()
    t:integer("thread_id")
    t:string("author"):default("Anonymous")
    t:text("body")
    t:timestamps()
  end, { if_not_exists = true })

  if Db.table("threads"):count() == 0 then
    local t1 = Db.table("threads"):insert_get_id({ title = "Welcome to Lyn Lua Forum!", body = "Ask questions about .lynlua JSX components, SQLite FFI, HMR, and Studio.", author = "Ada", tag = "announcements", votes = 12 })
    Db.table("threads"):insert({ title = "Tips for 0-JS static landing pages", body = "Avoid mutating local state or attaching event handlers and Lyn compiles zero bytes of JS.", author = "Grace", tag = "performance", votes = 7 })
    Db.table("replies"):insert({ thread_id = t1, author = "Linus", body = "LuaJIT FFI SQLite + SSE HMR feels instantaneous!" })
  end
end
