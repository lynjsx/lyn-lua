-- Reads tests/fixtures/api-shapes.txt, the answers lyn-php's docs/studio-api.md describes, and says where a real answer
-- differs: `name: type`; `name?` may be missing; `A|B` is one of both; `[T]` is a list; `{<name>: T}` has any names.
local T = require("harness")
local fs = require("lyn.util.fs")
local json = require("lyn.util.json")

local M = {}

local function parser(text)
  local tokens, at = {}, 1
  local rest = text
  while rest ~= "" do
    local skip = rest:match("^%s+")
    if skip then
      rest = rest:sub(#skip + 1)
    else
      local token = rest:match('^"[^"]*"') or rest:match("^<%w+>") or rest:match("^[%w_]+%??") or rest:sub(1, 1)
      tokens[#tokens + 1] = token
      rest = rest:sub(#token + 1)
    end
  end
  local value
  local function take(want)
    local token = tokens[at]
    if want and token ~= want then error("shapes: expected " .. want .. ", found " .. tostring(token) .. " at " .. at) end
    at = at + 1
    return token
  end
  local function one()
    local token = take()
    if token == "[" then
      local of = value()
      take("]")
      return { list = of }
    elseif token == "{" then
      local fields, order, any = {}, {}, nil
      repeat
        local name = take()
        take(":")
        if name:sub(1, 1) == "<" then
          any = value()
        else
          local bare = name:gsub("%?$", "")
          fields[bare] = { optional = bare ~= name, value = value() }
          order[#order + 1] = bare
        end
        local more = tokens[at] == ","
        if more then take(",") end
      until not more
      take("}")
      return { fields = fields, order = order, any = any }
    elseif token:sub(1, 1) == '"' then
      return { text = token:sub(2, -2) }
    end
    if not ({ string = 1, number = 1, bool = 1, null = 1, any = 1, ["true"] = 1 })[token] then error("shapes: what is " .. token .. "?") end
    return { kind = token }
  end
  function value()
    local options = { one() }
    while tokens[at] == "|" do
      take("|")
      options[#options + 1] = one()
    end
    return #options == 1 and options[1] or { options = options }
  end
  local out = value()
  if tokens[at] ~= nil then error("shapes: text after the end: " .. tokens[at]) end
  return out
end

local all
function M.all()
  if all then return all end
  all = {}
  local section, name, lines = nil, nil, {}
  local function finish()
    if name then all[section][name] = parser(table.concat(lines, "\n")) end
    name, lines = nil, {}
  end
  for line in (assert(fs.read_file(T.root .. "/tests/fixtures/api-shapes.txt"))):gmatch("[^\n]+") do
    local head = line:match("^%[(%l+)%]$")
    local action, first = line:match("^(%l[%w/-]*) = (.*)$")
    if head then
      finish()
      section = head
      all[section] = {}
    elseif action then
      finish()
      name, lines = action, { first }
    elseif name and line:sub(1, 1) ~= "#" then
      lines[#lines + 1] = line
    end
  end
  finish()
  return all
end

local function is_null(v) return v == nil or json.is_null(v) end

-- The first thing about v that isn't as the shape says, or nil
local function differs(shape, v, path)
  if shape.options then
    local first
    for _, option in ipairs(shape.options) do
      local why = differs(option, v, path)
      if not why then return nil end
      if type(v) == "table" and not is_null(v) and (option.fields or option.list) then first = first or why end
    end
    return first or path .. " is none of what it may be"
  elseif shape.text then
    return v ~= shape.text and path .. ' isn\'t "' .. shape.text .. '" but ' .. tostring(v) or nil
  elseif shape.list then
    if type(v) ~= "table" or is_null(v) or not (json.is_array(v) or next(v) == nil) then return path .. " isn't a list" end
    for i = 1, #v do
      local why = differs(shape.list, v[i], path .. "[" .. i .. "]")
      if why then return why end
    end
    return nil
  elseif shape.fields then
    if type(v) ~= "table" or is_null(v) or (json.is_array(v) and #v > 0) then return path .. " isn't an object" end
    for _, name in ipairs(shape.order) do
      local field = shape.fields[name]
      if v[name] == nil then
        if not field.optional then return path .. "." .. name .. " is missing" end
      else
        local why = differs(field.value, v[name], path .. "." .. name)
        if why then return why end
      end
    end
    for name, item in pairs(v) do
      if not shape.fields[name] then
        if not shape.any then return path .. "." .. tostring(name) .. " isn't in the document" end
        local why = differs(shape.any, item, path .. "." .. tostring(name))
        if why then return why end
      end
    end
    return nil
  end
  local kind = shape.kind
  if kind == "any" then return nil end
  if kind == "null" then return not is_null(v) and path .. " isn't null" or nil end
  if kind == "true" then return v ~= true and path .. " isn't true" or nil end
  local want = kind == "bool" and "boolean" or kind
  return type(v) ~= want and path .. " isn't a " .. kind .. " but " .. (is_null(v) and "null" or type(v)) or nil
end
M.differs = differs

-- What is wrong with an answer (decoded with null as json.null) of `api` ("studio" or "admin"), or nil
function M.problem(api, action, answer)
  local shape = M.all()[api][action]
  if not shape then return nil end
  return differs(shape, answer, action)
end

function M.parse(text) return parser(text) end

return M
