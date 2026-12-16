-- Fluent HTTP test assertion wrapper around Lyn HTTP Response.
local json = require("lyn.util.json")

local M = {}
M.__index = M

function M.new(response)
  return setmetatable({ response = response, status = response.status, headers = response.headers, body = response.body }, M)
end

function M:assert_status(expected)
  if self.status ~= expected then
    error(string.format("Expected HTTP %d, got %d (body: %s)", expected, self.status, tostring(self.body):sub(1, 200)))
  end
  return self
end

function M:assert_ok() return self:assert_status(200) end

function M:assert_redirect(location)
  if self.status < 300 or self.status >= 400 then
    error("Expected redirect 3xx, got HTTP " .. tostring(self.status))
  end
  if location and self:header("location") ~= location then
    error("Expected redirect to '" .. location .. "', got '" .. tostring(self:header("location")) .. "'")
  end
  return self
end

function M:header(name)
  local low = name:lower()
  for k, v in pairs(self.headers or {}) do
    if k:lower() == low then return v end
  end
  return nil
end

function M:assert_header(name, expected)
  local got = self:header(name)
  if got == nil then error("Missing expected header: " .. name) end
  if expected and got ~= expected then
    error("Expected header " .. name .. "='" .. expected .. "', got '" .. tostring(got) .. "'")
  end
  return self
end

function M:assert_see(needle)
  if not tostring(self.body):find(needle, 1, true) then
    error("Expected body to contain: " .. needle)
  end
  return self
end

function M:assert_dont_see(needle)
  if tostring(self.body):find(needle, 1, true) then
    error("Expected body NOT to contain: " .. needle)
  end
  return self
end

function M:json()
  local dec, err = json.decode(self.body or "")
  if err then error("Response is not valid JSON: " .. tostring(err) .. " (" .. tostring(self.body):sub(1, 150) .. ")") end
  return dec
end

function M:assert_json(subset)
  local data = self:json()
  if type(subset) == "table" then
    for k, v in pairs(subset) do
      if data[k] ~= v then
        error(string.format("Expected JSON[%s]=%s, got %s", tostring(k), tostring(v), tostring(data[k])))
      end
    end
  end
  return self
end

return M
