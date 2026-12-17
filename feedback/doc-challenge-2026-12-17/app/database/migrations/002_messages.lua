local Schema = require("lyn.db.schema")
return {
  up = function()
    Schema.create("messages", function(t)
      t:id()
      t:string("author")
      t:string("body")
      t:timestamps()
    end, { if_not_exists = true })
    Schema.create("attachments", function(t)
      t:id()
      t:string("filename")
      t:string("storage_path")
      t:string("mime_type")
      t:integer("size_bytes")
      t:timestamps()
    end, { if_not_exists = true })
  end,
  down = function() Schema.drop_if_exists("messages"); Schema.drop_if_exists("attachments") end,
}
