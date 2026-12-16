-- OpenResty / Nginx-Lua & generic Lua web framework adapter (equivalent to Lyn\Laravel in lyn-php).
local Request = require("lyn.http.request")

local M = {}

-- Handle an OpenResty request (`ngx` global passed explicitly or read from _G.ngx).
function M.handle_ngx(app, ngx_obj)
  local ngx = ngx_obj or _G.ngx
  assert(type(ngx) == "table", "OpenResty ngx table is required")
  if ngx.req and ngx.req.read_body then ngx.req.read_body() end

  local method = ngx.req.get_method()
  local uri = ngx.var and ngx.var.request_uri or "/"
  local headers = ngx.req.get_headers() or {}
  local body = (ngx.req.get_body_data and ngx.req.get_body_data()) or ""
  local remote = ngx.var and ngx.var.remote_addr or "127.0.0.1"

  local req = Request.new({
    method = method,
    uri = uri,
    headers = headers,
    body = body,
    ip = remote,
    raw_peer = remote,
  })
  local res = app:handle(req)

  ngx.status = res.status
  for k, v in pairs(res.headers or {}) do
    ngx.header[k] = v
  end
  if res.cookies and #res.cookies > 0 then
    ngx.header["Set-Cookie"] = res.cookies
  end
  if method ~= "HEAD" and ngx.print then
    ngx.print(res.body)
  end
  return res
end

-- Render a single Lyn component island inside any external Lua template engine (e.g. Lapis / Sailor / Lustache)
function M.island(app, component_fqn, props)
  app.project:refresh()
  local ComponentRegistry = require("lyn.runtime.component_registry")
  return tostring(ComponentRegistry.render(component_fqn, props or {}))
end

return M
