local Schema = require("lyn.db.schema")
return {
  up = function()
    Schema.create("users", function(t)
      t:id()
      t:string("name")
      t:string("email"):unique()
      t:string("password_hash")
      t:string("role"):default("member")
      t:timestamps()
    end, { if_not_exists = true })
  end,
  down = function() Schema.drop_if_exists("users") end,
}
