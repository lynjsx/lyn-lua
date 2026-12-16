-- File-based Page & JSON Endpoint RouteTable with dynamic {param} matching, nested Layout.lynlua stacking, and NotFound.lynlua.
local str = require("lyn.util.str")

local M = {}
M.__index = M

local function compile_pattern(path)
  local placeholders = {}
  local norm = "/" .. tostring(path or "/"):gsub("^/+", ""):gsub("/+$", "")
  if norm == "/" then
    return "^/$", placeholders, 1000
  end
  local segs = str.split(norm:sub(2), "/")
  local parts = {}
  local specificity = 0
  for _, seg in ipairs(segs) do
    local wname = seg:match("^{([A-Za-z_][A-Za-z0-9_]*)%*}$")
    local pname = not wname and seg:match("^{([A-Za-z_][A-Za-z0-9_]*)}$") or nil
    if wname then
      placeholders[#placeholders + 1] = wname
      parts[#parts + 1] = "(.+)"
      specificity = specificity + 0
    elseif pname then
      placeholders[#placeholders + 1] = pname
      parts[#parts + 1] = "([^/]+)"
      specificity = specificity + 1
    else
      parts[#parts + 1] = seg:gsub("([%^%$%(%)%%%.%[%]%*%+%-%?])", "%%%1")
      specificity = specificity + 10
    end
  end
  return "^/" .. table.concat(parts, "/") .. "$", placeholders, specificity
end

function M.new()
  return setmetatable({
    pages = {},
    endpoints = {},
    not_found = nil,
  }, M)
end

function M:add_page(entry)
  local pat, placeholders, spec = compile_pattern(entry.path)
  self.pages[#self.pages + 1] = {
    path = entry.path,
    pattern = pat,
    placeholders = placeholders,
    specificity = spec,
    component = entry.component,
    layouts = entry.layouts or {},
    params = entry.params or {},
    meta = entry.meta or {},
    source = entry.source or "",
  }
end

function M:add_endpoint(entry)
  local pat, placeholders, spec = compile_pattern(entry.path)
  local method = (entry.method or "GET"):upper()
  self.endpoints[#self.endpoints + 1] = {
    method = method,
    path = entry.path,
    pattern = pat,
    placeholders = placeholders,
    specificity = spec,
    fn = entry.fn,
    params = entry.params or {},
    meta = entry.meta or {},
    source = entry.source or "",
    takes_body = method == "POST" or method == "PUT" or method == "PATCH",
  }
end

function M:set_not_found(entry)
  self.not_found = entry
end

function M:finalize()
  table.sort(self.pages, function(a, b)
    if a.specificity ~= b.specificity then return a.specificity > b.specificity end
    return a.path < b.path
  end)
  table.sort(self.endpoints, function(a, b)
    if a.specificity ~= b.specificity then return a.specificity > b.specificity end
    if a.path ~= b.path then return a.path < b.path end
    return a.method < b.method
  end)
end

function M:all_pages()
  return self.pages
end

function M:all_endpoints()
  return self.endpoints
end

function M:for_component(fqn)
  for _, p in ipairs(self.pages) do
    if p.component == fqn then return p end
  end
  return nil
end

local function norm_req_path(p)
  local clean = tostring(p or "/"):gsub("/+$", "")
  return clean == "" and "/" or clean
end

function M:match_page(path)
  local clean = norm_req_path(path)
  for _, p in ipairs(self.pages) do
    local caps = { clean:match(p.pattern) }
    if #caps > 0 or (clean == "/" and p.path == "/") then
      local params = {}
      for i, name in ipairs(p.placeholders) do
        params[name] = str.url_decode(caps[i] or "")
      end
      return p, params
    end
  end
  return nil, nil
end

function M:match_endpoint(method, path)
  local clean = norm_req_path(path)
  local m = tostring(method or "GET"):upper()
  local matched_methods = {}
  for _, ep in ipairs(self.endpoints) do
    local caps = { clean:match(ep.pattern) }
    if #caps > 0 or (clean == "/" and ep.path == "/") then
      if ep.method == m or (m == "HEAD" and ep.method == "GET") then
        local params = {}
        for i, name in ipairs(ep.placeholders) do
          params[name] = str.url_decode(caps[i] or "")
        end
        return ep, params, nil
      end
      matched_methods[#matched_methods + 1] = ep.method
    end
  end
  if #matched_methods > 0 then
    return nil, nil, matched_methods
  end
  return nil, nil, nil
end

return M
