-- The JSON object a call to Studio's or the Admin Console's API sends, read by field: a field of the wrong type is a
-- 422 that names it, never whatever Lua makes of it (tostring() of a list is "table: 0x...").
local RpcError = require("lyn.runtime.rpc_error")
local json = require("lyn.util.json")
local str = require("lyn.util.str")

local M = {}
M.__index = M

-- Past 2^53 a number from JSON isn't exact any more: such ids are sent as text
local MAX_SAFE = 9007199254740991

-- The request's body; an empty one has no fields. Invalid JSON, a list or a plain value: 400.
function M.of(req, opts)
  if req.body_too_large then RpcError.raise("Payload Too Large", 413) end
  local fields = {}
  if str.trim(req.body or "") ~= "" then
    local err
    fields, err = json.decode(req.body, { null_value = json.null })
    if err or type(fields) ~= "table" or json.is_null(fields) or json.is_array(fields) then
      RpcError.raise("Send a JSON object", 400)
    end
  elseif opts and opts.required then
    RpcError.raise("Send a JSON object", 400)
  end
  return setmetatable({ fields = fields }, M)
end

local function wrong(key, what) RpcError.raise('"' .. key .. '" must ' .. what, 422) end

function M:value(key)
  local v = self.fields[key]
  if json.is_null(v) then return nil end
  return v
end

function M:has(key) return self:value(key) ~= nil end

local function as_text(v) return type(v) == "number" and json.encode_number(v) or v end

-- Text (or a number, as text); "" when it is missing or null
function M:text(key)
  local v = self:value(key)
  if v == nil then return "" end
  if type(v) ~= "string" and type(v) ~= "number" then wrong(key, "be text") end
  return as_text(v)
end

-- An id as it was sent, a number or text: "7" and 7 can be different ids. nil when it is missing, null or "".
function M:id(key)
  key = key or "id"
  local v = self:value(key)
  if v == nil or (type(v) == "string" and str.trim(v) == "") then return nil end
  if type(v) == "string" then return v end
  if type(v) ~= "number" or v ~= math.floor(v) then wrong(key, "be an id: a whole number or text") end
  if math.abs(v) > MAX_SAFE then wrong(key, "be sent as text when it is past 2^53") end
  return v
end

-- The id of a row whose ids count up from 1: a number, or its digits as text when it is past 2^53. nil when it is
-- missing, null, "" or 0.
function M:row_id(key)
  key = key or "id"
  local v = self:id(key)
  if v == nil or v == 0 then return nil end
  local digits = str.trim(as_text(v)):gsub("^%+", "")
  local significant = digits:match("^0*([1-9]%d*)$")
  if not significant or #significant > 19 or (#significant == 19 and significant > "9223372036854775807") then
    wrong(key, "be a whole number, 1 or more")
  end
  local n = tonumber(significant)
  return n <= MAX_SAFE and n or significant
end

function M:number(key, default, min, max)
  local v = self:value(key)
  if v == nil then return default end
  local n = (type(v) == "number" or type(v) == "string") and str.integer(v) or nil
  if not n then wrong(key, "be a whole number") end
  return math.max(min, math.min(max, n))
end

local FLAGS = { ["1"] = true, ["0"] = false, [""] = false }

-- True only for true (also 1 and "1"): a field that switches something on must not do so by its type
function M:flag(key)
  local v = self:value(key)
  if v == nil or v == false or v == 0 then return false end
  if v == true or v == 1 then return true end
  local known = type(v) == "string" and FLAGS[v]
  if known == nil or type(v) ~= "string" then wrong(key, "be true or false") end
  return known
end

-- A list of texts or whole numbers, as text; {} when it is missing or null
function M:texts(key)
  local list = self:value(key)
  if list == nil then return {} end
  if type(list) ~= "table" or not json.is_array(list) then wrong(key, "be a list") end
  local out = {}
  for i = 1, #list do
    local v = list[i]
    if type(v) ~= "string" and not (type(v) == "number" and v == math.floor(v)) then
      wrong(key, "hold only texts and whole numbers")
    end
    out[i] = as_text(v)
  end
  return out
end

-- A list of row ids (see row_id())
function M:row_ids(key)
  local out = {}
  for i, id in ipairs(self:texts(key)) do
    local one = setmetatable({ fields = { [key] = id } }, M)
    out[i] = one:row_id(key) or wrong(key, "hold ids")
  end
  return out
end

return M
