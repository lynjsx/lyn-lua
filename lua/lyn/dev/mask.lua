-- The one place that takes secrets out of the messages of errors before a page shows them (Lyn Studio, the Admin
-- Console, the development error page) or Studio keeps them: a driver's message can repeat the address it was given, password included.
local Env = require("lyn.config.env")
local Text = require("lyn.dev.text")
local fs = require("lyn.util.fs")
local str = require("lyn.util.str")

local M = {}

M.TEXT = "••••••••"
local BYTES = 64 * 1024 -- more of a message than this isn't even looked at

-- What a shell sets to a path, not to a secret, whatever the name looks like
local PATHS = { PWD = true, OLDPWD = true, SSH_AUTH_SOCK = true }

-- Whether a setting is such a path, or a folder: the app's own is in the message of each error in its files
local function is_path(key, value)
  return PATHS[key] or value:sub(1, 1) == "/" and not value:find("%z") and fs.is_dir(value)
end

-- The values of secret settings, as they are and as they are in an address; the longest first
local function settings()
  local out = {}
  for key, value in pairs(Env.all()) do
    value = tostring(value)
    if #value >= 4 and Env.is_secret_key(key) and not is_path(key, value) then -- (a shorter one is in every text)
      out[#out + 1] = value
      local encoded = str.raw_url_encode(value)
      if encoded ~= value then out[#out + 1] = encoded end
    end
  end
  table.sort(out, function(a, b) return #a > #b end)
  return out
end

-- Whether a text ends with a quote that closes: one at the start, or after a sign (dsn=':secret@host'), opens. (Also \",
-- in JSON that is a text of other JSON.)
local function quote_ends(text)
  local name = text:match("^(.-)[\"'\\]*$")
  return text:find("[\"']$") ~= nil and name ~= "" and not name:find("[%(<%[{=,;:`]$")
end

-- A word without what an address in it has before its last @ (S3cr/et@1 is a password somebody has):
-- redis://app:secret@host, and app:secret@host as many clients are given it. ann@x.example has no password and stays.
local function address(word)
  local before, after = word:match("^(.*)(@[^@]*)$")
  if not before then return nil end
  local scheme = before:match("^.-://()")
  if scheme then return before:sub(1, scheme - 1) .. M.TEXT .. after end
  -- The first colon with something behind it; not one after a closing quote, as in {"id":7,"to":"ann@x.example"}
  local colon = 0
  while true do
    colon = before:find(":", colon + 1, true)
    if not colon then return nil end
    if colon < #before and not quote_ends(before:sub(math.max(1, colon - 8), colon - 1)) then
      local user = colon
      while user > 1 and not before:find("^[\"'`(<%[{=,;]", user - 1) do user = user - 1 end
      return before:sub(1, user - 1) .. M.TEXT .. after
    end
  end
end

local FIELDS = { "[Pp][Aa][Ss][Ss][Ww][Oo][Rr][Dd]", "[Pp][Aa][Ss][Ss][Ww][Dd]", "[Pp][Ww][Dd]" }

-- `password=` and the like without their values
local function fields(text)
  for _, field in ipairs(FIELDS) do
    local out, at = {}, 1
    while true do
      local _, to = text:find(field .. "%s*=%s*", at)
      if not to then break end
      local quote = text:match("^[\"']", to + 1)
      local last = quote and (text:find(quote, to + 2, true) or #text) or (text:find("[%s;,&)]", to + 1) or #text + 1) - 1
      out[#out + 1] = text:sub(at, to)
      if last > to then out[#out + 1] = M.TEXT end
      at = last + 1
    end
    if at > 1 then text = table.concat(out) .. text:sub(at) end
  end
  return text
end

-- A text without the user and password of an address (also one that can't be parsed, or without a scheme). With
-- in_markup, for JSON and pages, an address ends where its quotes or its tag do.
function M.addresses(text, in_markup)
  if not text:find("@", 1, true) then return text end
  return (text:gsub(in_markup and "[^%s\"'<>]+" or "%S+", address))
end

-- A message without the user and password of an address, the values of `password=` and the like, and the values of
-- secret settings
function M.secrets(message)
  message = str.utf8_sanitize(tostring(message))
  for _, secret in ipairs(settings()) do message = str.replace_all(message, secret, M.TEXT) end
  return fields(M.addresses(message))
end

-- Names of fields, columns and headers whose values are secrets
local SECRET_NAMES = {
  "password", "passwd", "pwd", "passphrase", "secret", "token", "apikey", "privatekey", "credential", "authorization",
  "creditcard", "cardnumber", "cvv",
}

function M.is_secret_name(k)
  k = tostring(k or "")
  local low = k:gsub("[^%w]+", ""):lower() -- apiKey, api_key, api-key
  for _, word in ipairs(SECRET_NAMES) do
    if low:find(word, 1, true) then return true end
  end
  return (" " .. k:lower() .. " "):find("[^%a]ssn[^%a]") ~= nil -- not className
end

-- The value of a request or response header, or TEXT for one that carries a secret
function M.header(name, value)
  name = tostring(name):gsub("-", "_"):lower()
  if name == "cookie" or name == "set_cookie" or Env.is_secret_key(name) then return M.TEXT end
  return M.secrets(M.url(value))
end

-- An address without the values of secret names in its query: /reset?token=. In an address in it too:
-- /login?next=/reset?token=. is_secret: which names are secret, as Env.is_secret_key unless given.
function M.url(url, is_secret)
  is_secret = is_secret or Env.is_secret_key
  return (tostring(url):gsub("([?&;])([^=&;?#%s]+)=([^&;#%s]+)", function(sign, name, value)
    if is_secret(str.url_decode(name)) or M.holds_secret(value, is_secret) then return sign .. name .. "=" .. M.TEXT end
  end))
end

-- Whether a value of a query is an address with a secret in its own query, however often it is encoded
function M.holds_secret(value, is_secret)
  is_secret = is_secret or Env.is_secret_key
  for _ = 1, 4 do
    for name in value:gmatch("[?&;]([^=&;?#%s]+)=[^&;#%s]") do
      if is_secret(str.url_decode(name)) then return true end
    end
    local plain = str.raw_url_decode(value)
    if plain == value then return false end
    value = plain
  end
  return true -- (encoded more often than any program does: what it says isn't known)
end

-- What secrets() leaves of a message, at most 1,000 characters of it
function M.message(message)
  return Text.cut(M.secrets((Text.start(tostring(message), BYTES))), Text.SHORT)
end

return M
