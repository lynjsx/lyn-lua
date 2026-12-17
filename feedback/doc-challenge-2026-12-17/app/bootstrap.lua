local Lyn = require("lyn")
local fs = require("lyn.util.fs")
local Session = require("lyn.auth.session")
local Auth = require("lyn.auth.auth")
local Storage = require("lyn.storage.storage")
local Live = require("lyn.live.live")

-- Lyn has loaded the project's .env before this runs (variables already set in the environment win).
return function(project)
  Lyn.Db.connect("sqlite:" .. fs.join(project.root, "storage", "app.sqlite"), { wal = true })
  Session.configure({
    cookie_name = "lyn_session",
    ttl = 7200,
    same_site = "Lax",
    directory = fs.join(project.root, "storage", "sessions"),
  })
  Auth.configure({
    table = "users",
    id_column = "id",
    identity_column = "email",
    password_column = "password_hash",
    login_redirect = "/login",
  })
  Auth.define_gate("admin", function(user)
    return user and user.role == "admin"
  end)
  Storage.configure({
    default = "local",
    disks = {
      ["local"] = { driver = "local", root = fs.join(project.root, "storage", "uploads"), url_prefix = "/storage" },
    },
  })
  Live.watch("messages")
end
