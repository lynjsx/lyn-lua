-- .env parser, environment variable accessor, secret masking, and production secret enforcement.
local fs = require("lyn.util.fs")
local str = require("lyn.util.str")

local M = {}

M.MIN_SECRET_BYTES = 32
M.SECRET_PATTERNS = {
  "SECRET", "KEY", "PASSWORD", "PASS", "TOKEN", "AUTH", "PRIVATE", "CREDENTIAL", "DSN", "WEBHOOK"
}

local values = {}

local function coerce(raw)
  if raw == nil then return nil end
  local low = tostring(raw):lower()
  if low == "true" or low == "(true)" then return true end
  if low == "false" or low == "(false)" then return false end
  if low == "null" or low == "(null)" then return nil end
  if low == "empty" or low == "(empty)" then return "" end
  return raw
end

function M.parse(content, override)
  content = tostring(content or ""):gsub("^\239\187\191", "")
  if content:find("%z") then error("The .env file isn't UTF-8 text (UTF-16, perhaps): save it as UTF-8", 0) end
  local raw_map = {}
  local lines = str.split(content:gsub("\r\n", "\n"):gsub("\r", "\n"), "\n")
  local i = 1
  local n = #lines
  while i <= n do
    local line = str.trim(lines[i])
    i = i + 1
    if line ~= "" and line:sub(1, 1) ~= "#" then
      if line:match("^export%s+") then
        line = str.trim(line:gsub("^export%s+", "", 1))
      end
      local eq = line:find("=", 1, true)
      if eq then
        local key = str.trim(line:sub(1, eq - 1))
        if key:match("^[A-Za-z_][A-Za-z0-9_]*$") then
          local val_raw = str.ltrim(line:sub(eq + 1))
          local quote = val_raw:sub(1, 1)
          local parsed, interpolate
          if quote == "'" or quote == '"' then
            interpolate = (quote == '"')
            local buf = { val_raw:sub(2) }
            local closed = false
            local function find_closing(s)
              local j = 1
              while j <= #s do
                local ch = s:sub(j, j)
                if quote == '"' and ch == "\\" then
                  j = j + 2
                elseif ch == quote then
                  return j
                else
                  j = j + 1
                end
              end
              return nil
            end
            local cpos = find_closing(buf[1])
            if cpos then
              buf[1] = buf[1]:sub(1, cpos - 1)
              closed = true
            else
              while i <= n do
                local nxt = lines[i]
                i = i + 1
                local cp = find_closing(nxt)
                if cp then
                  buf[#buf + 1] = nxt:sub(1, cp - 1)
                  closed = true
                  break
                else
                  buf[#buf + 1] = nxt
                end
              end
            end
            parsed = table.concat(buf, "\n")
            if not closed then
              parsed = str.trim(parsed)
            end
            if quote == '"' then
              parsed = parsed:gsub("\\(.)", function(c)
                if c == "n" then return "\n"
                elseif c == "r" then return "\r"
                elseif c == "t" then return "\t"
                elseif c == '"' then return '"'
                elseif c == "\\" then return "\\"
                elseif c == "$" then return "$"
                end
                return "\\" .. c
              end)
            end
          else
            interpolate = true
            -- Strip inline comment preceded by whitespace
            local hash_pos = val_raw:find("%s+#")
            if hash_pos then
              val_raw = val_raw:sub(1, hash_pos - 1)
            end
            parsed = str.rtrim(val_raw)
          end
          raw_map[key] = { val = parsed, interp = interpolate }
        end
      end
    end
  end

  local resolved = {}
  local resolving = {}

  local function resolve_key(k)
    if resolved[k] ~= nil then return resolved[k] end
    if resolving[k] then return "" end
    local entry = raw_map[k]
    if not entry then
      local existing = values[k]
      if existing ~= nil then return existing end
      return fs.getenv(k) or ""
    end
    resolving[k] = true
    local v = entry.val
    if entry.interp then
      v = v:gsub("%${([A-Za-z_][A-Za-z0-9_]*)([^}]*)}", function(var, rest)
        local fallback
        if rest:sub(1, 2) == ":-" then
          fallback = rest:sub(3)
        end
        local sub = resolve_key(var)
        if (sub == nil or sub == "") and fallback ~= nil then
          return fallback
        end
        return sub or ""
      end)
    end
    resolving[k] = nil
    resolved[k] = v
    return v
  end

  local out = {}
  for k in pairs(raw_map) do
    local v = resolve_key(k)
    if override or (values[k] == nil and fs.getenv(k) == nil) then
      out[k] = v
    else
      out[k] = values[k] or fs.getenv(k)
    end
  end
  return out
end

function M.load(path, override)
  if not fs.is_file(path) then
    return {}
  end
  local content = assert(fs.read_file(path))
  local parsed = M.parse(content, override)
  for k, v in pairs(parsed) do
    if override or (values[k] == nil and fs.getenv(k) == nil) then
      values[k] = v
      fs.setenv(k, v)
    end
  end
  return parsed
end

function M.get(key, default)
  local v = values[key]
  if v == nil then
    v = fs.getenv(key)
  end
  if v == nil then
    return default
  end
  local c = coerce(v)
  if c == nil then return default end
  return c
end

function M.require(key)
  local v = M.get(key)
  if v == nil or v == "" then
    error("Required environment variable '" .. tostring(key) .. "' is not set")
  end
  return tostring(v)
end

-- The raw string value (no "true"/"42"/"null" coercion), for secrets and other opaque strings.
function M.raw(key)
  local v = values[key]
  if v == nil then v = fs.getenv(key) end
  if v == nil or v == "" then return nil end
  return tostring(v)
end

function M.unset(key)
  values[key] = nil
  fs.unsetenv(key)
end

function M.set(key, value)
  if value == nil then return M.unset(key) end
  values[key] = tostring(value)
  fs.setenv(key, tostring(value))
end

function M.has(key)
  return values[key] ~= nil or fs.getenv(key) ~= nil
end

-- Names of an environment where somebody develops or tests, in any case of the letters
local DEVELOPMENT = { development = true, dev = true, ["local"] = true, test = true, testing = true }

-- The variable that names the environment, and the name
local function stage()
  for _, key in ipairs({ "LYN_ENV", "APP_ENV" }) do -- (`LYN_ENV=`, left empty, says nothing)
    local name = str.trim(tostring(M.get(key, "")))
    if name ~= "" then return key, name end
  end
end

-- What to tell the developer when this is production only because the name of the environment isn't known, or nil
function M.unknown_stage()
  local key, name = stage()
  local low = name and name:lower()
  if not name or DEVELOPMENT[low] or low == "production" or low == "prod" then return nil end
  -- (it may come from outside: no control characters, and not a whole file)
  name = name:sub(1, 60):gsub("[^\32-\126]+", "?")
  return key .. "=" .. name .. " counts as production. Where you develop, write local, development or test"
end

local said = {}

-- A name that isn't one of development, dev, local, test and testing counts as production too ("staging", or a
-- misspelled "prodution"), and the log says so once. Without either variable it is development.
function M.is_production()
  local _, name = stage()
  if not name or DEVELOPMENT[name:lower()] then return false end
  local note = M.unknown_stage()
  if note and not said[note] then
    said[note] = true
    io.stderr:write("[lyn] " .. note .. "\n")
  end
  return true
end

function M.check_secret(secret, what)
  what = what or "APP_KEY"
  if M.is_production() and (type(secret) ~= "string" or #secret < M.MIN_SECRET_BYTES) then
    error(string.format("%s must be at least %d bytes in production", what, M.MIN_SECRET_BYTES))
  end
  return secret
end

function M.is_secret_key(key)
  local up = tostring(key or ""):upper()
  for _, pat in ipairs(M.SECRET_PATTERNS) do
    if up:find(pat, 1, true) then return true end
  end
  return false
end

function M.all()
  local out = {}
  for k, v in pairs(values) do
    out[k] = v
  end
  return out
end

function M.masked()
  local out = {}
  local keys = {}
  for k in pairs(values) do keys[#keys + 1] = k end
  table.sort(keys)
  for _, k in ipairs(keys) do
    local v = values[k]
    if M.is_secret_key(k) then
      out[k] = (v == nil or v == "") and "(empty)" or "••••••••"
    else
      out[k] = v
    end
  end
  return out
end

-- Splits a string into characters: a UTF-8 continuation byte stays with the character before it, so a
-- multibyte character is never cut in half (and no byte is ever dropped, even from invalid UTF-8).
local function chars_of(s)
  local chars = {}
  for i = 1, #s do
    local b = s:byte(i)
    if b >= 128 and b <= 191 and #chars > 0 then
      chars[#chars] = chars[#chars] .. string.char(b)
    else
      chars[#chars + 1] = string.char(b)
    end
  end
  return chars
end

-- Hides the middle of a value, keeping a few characters at each end so two values can be told apart. Short
-- values are hidden whole, so the ends never give most of them away. Counts characters, not bytes.
function M.mask_middle(value)
  local chars = chars_of(tostring(value or ""))
  local n = #chars
  if n < 8 then return "••••••••" end
  local keep = n >= 16 and 4 or 2
  return table.concat(chars, "", 1, keep) .. "••••••••" .. table.concat(chars, "", n - keep + 1, n)
end

-- The loaded variables for Studio's .env view, sorted by key: { key, value, masked }. A secret's value has its
-- middle hidden ("sk_l••••••••3f9a"); the full value is only sent when asked for, through M.loaded(). An empty
-- secret is shown as "(empty)", as M.masked() shows it, and stays marked masked so Copy fetches the real value.
function M.partly_masked()
  local keys = {}
  for k in pairs(values) do keys[#keys + 1] = k end
  table.sort(keys)
  local out = {}
  for _, k in ipairs(keys) do
    local v = values[k]
    if not M.is_secret_key(k) then
      out[#out + 1] = { key = k, value = v, masked = false }
    elseif v == nil or v == "" then
      out[#out + 1] = { key = k, value = "(empty)", masked = true }
    else
      out[#out + 1] = { key = k, value = M.mask_middle(v), masked = true }
    end
  end
  return out
end

-- A value loaded from a .env file or set with M.set() (not the process environment), or nil.
function M.loaded(key)
  if type(key) ~= "string" then return nil end
  return values[key]
end

function M.reset()
  values = {}
end

return M
