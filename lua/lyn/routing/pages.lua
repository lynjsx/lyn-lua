-- Full HTML document & SPA page renderer (<lyn-slot>, metas, CSRF, Permissions, HMR, Server-Timing).
local Html = require("lyn.runtime.html")
local Page = require("lyn.runtime.page")
local Context = require("lyn.runtime.context")
local ComponentContext = require("lyn.runtime.component_context")
local ComponentRegistry = require("lyn.runtime.component_registry")
local BrowserRuntime = require("lyn.runtime.browser_runtime")
local Attributes = require("lyn.http.attributes")
local Response = require("lyn.http.response")
local Session = require("lyn.auth.session")
local Permissions = require("lyn.permissions")
local crypto = require("lyn.util.crypto")
local json = require("lyn.util.json")
local str = require("lyn.util.str")
local fs = require("lyn.util.fs")

local M = {}

-- A page's typed @param (from its path, or else from the query string). Returns the value, or nil and false when
-- the text doesn't fit the type: int takes whole numbers only, float any finite decimal, bool 1/0, true/false,
-- yes/no, on/off. An empty query value counts as absent.
local function coerce_param(val, pinfo)
  local function absent()
    if pinfo.has_default then return pinfo.default, true end
    return nil, true
  end
  if val == nil or val == "" then return absent() end
  local t = (pinfo.type or "string"):lower()
  if t == "int" or t == "integer" then
    local n = str.integer(val)
    if not n then return nil, false end
    return n, true
  elseif t == "float" or t == "number" then
    local n = str.decimal(val)
    if not n then return nil, false end
    return n, true
  elseif t == "bool" or t == "boolean" then
    local low = tostring(val):lower()
    if low == "1" or low == "true" or low == "yes" or low == "on" then return true, true end
    if low == "0" or low == "false" or low == "no" or low == "off" then return false, true end
    return nil, false
  elseif t == "string" then
    if type(val) ~= "string" then return nil, false end -- tags[]=a&tags[]=b for a string
  end
  return val, true
end

-- Whether the page's browser code reads the list of permissions: others don't ask the database for it
local function asks_for_permissions(js) return js:find("is_allowed", 1, true) ~= nil end

-- The title of a page that has none: the app's name of lyn.json, of .env, or of the folder
function M.app_name(project)
  for _, name in ipairs({ project.name or "", fs.getenv("APP_NAME") or "" }) do
    if type(name) == "string" and name:find("%S") then return name end
  end
  return project.root and fs.basename(project.root) or "Lyn App"
end

-- Render a matched page route (or NotFound fallback) into an HTTP Response
function M.render(project, route, route_params, req, opts)
  opts = opts or {}
  local compile_ms = opts.compile_ms or 0
  local t0 = fs.hrtime_ms()

  local function execute_render()
    Page.reset(req.path)
    ComponentContext.reset("pe-" .. crypto.random_hex(3) .. "-")
    ComponentRegistry.reset_used()

    -- Bind path + query params to component props
    -- A path value that doesn't fit its type is a 404 (no such page); a query value that doesn't is ignored, so the
    -- default applies (DC-25)
    local props = {}
    for _, p in ipairs(route.params or {}) do
      local raw = route_params[p.name]
      local from_path = raw ~= nil
      if raw == nil then raw = req.query[p.name] end
      local v, fits = coerce_param(raw, p)
      if not fits then
        if from_path then return M.render_not_found(project, req, opts, true) end
        v = coerce_param(nil, p)
      end
      props[p.name] = v
    end
    for k, v in pairs(route_params or {}) do
      if props[k] == nil then props[k] = v end
    end

    -- A page inside a layout this visitor may not see (@permission on the layout) isn't run at all: its title, meta
    -- tags and redirects would tell what the layout hides.
    local hidden = false
    for _, layout_fqn in ipairs(route.layouts or {}) do
      if ComponentRegistry.refusal(layout_fqn) then hidden = true end
    end

    local ok, body_res
    if hidden then ok, body_res = true, "" else ok, body_res = pcall(ComponentRegistry.render, route.component, props) end
    if not ok then
      if Page.is_redirect_signal(body_res) then
        if body_res.external then return Response.redirect_external(body_res.url, body_res.status) end
        return Response.redirect(body_res.url, body_res.status)
      end
      if Page.is_not_found_signal(body_res) then
        return M.render_not_found(project, req, opts, true)
      end
      error(body_res, 0)
    end

    local inner_html = Html.child(body_res)
    local layouts = route.layouts or {}

    -- Wrap inside nested layouts from innermost to outermost, with <lyn-slot> boundaries
    local current_html = inner_html
    for i = #layouts, 1, -1 do
      local layout_fqn = layouts[i]
      local slot_html = '<lyn-slot data-pe-slot="' .. Html.escape(layout_fqn) .. '">' .. current_html .. "</lyn-slot>"
      local lok, lres = pcall(ComponentRegistry.render, layout_fqn, { children = Html.raw(slot_html) })
      if not lok then
        if Page.is_redirect_signal(lres) then
          if lres.external then return Response.redirect_external(lres.url, lres.status) end
          return Response.redirect(lres.url, lres.status)
        end
        if Page.is_not_found_signal(lres) then
          return M.render_not_found(project, req, opts, true)
        end
        error(lres, 0)
      end
      current_html = Html.child(lres)
    end

    local root_wrapped = '<lyn-slot data-pe-slot="">' .. current_html .. "</lyn-slot>"
    local snap = Page.snapshot()
    local nav_mode = project.navigation or "spa"
    local spa = nav_mode == "spa"
    local hot = opts.hot == true
    local comp_js = ComponentRegistry.used_js(ComponentRegistry.may_have_maps(req))
    local scripts = BrowserRuntime.scripts_for({
      runtime_path = opts.runtime_path or "/_lyn/lyn.js",
      component_js = comp_js,
      spa = spa,
      hot = hot,
      inline_runtime = opts.inline_runtime == true,
    })

    local metas = {
      '<meta charset="utf-8">',
      '<meta name="viewport" content="width=device-width, initial-scale=1">',
      '<meta name="lyn-navigation" content="' .. Html.escape(nav_mode) .. '">',
      '<meta name="lyn-layouts" content="' .. Html.escape(table.concat(layouts, ",")) .. '">',
      '<meta name="lyn-version" content="' .. Html.escape(BrowserRuntime.version()) .. '">',
      '<meta name="lyn-rpc" content="' .. Html.escape(opts.rpc_path or "/_lyn/rpc") .. '">',
    }
    if hot then
      metas[#metas + 1] = '<meta name="lyn-hmr" content="' .. Html.escape(opts.hmr_path or "/_lyn/hmr") .. '">'
    end
    local csrf = Session.peek_csrf_token() -- no new session per cookieless page view (H-11)
    if csrf and csrf ~= "" then
      metas[#metas + 1] = '<meta name="csrf-token" content="' .. Html.escape(csrf) .. '">'
    end
    if asks_for_permissions(comp_js) and Permissions.is_active() then
      local eff = Permissions.effective_permissions()
      metas[#metas + 1] = '<meta name="lyn-permissions" content="' .. Html.escape(json.encode(json.array(eff))) .. '">'
    end
    if snap.head and snap.head ~= "" then
      metas[#metas + 1] = snap.head
    end

    local title_html = Html.escape(snap.title or opts.default_title or M.app_name(project))
    local lang = Html.escape(opts.lang or "en")

    local doc = "<!doctype html>\n<html lang=\"" .. lang .. "\">\n<head>\n"
      .. table.concat(metas, "\n") .. "\n"
      .. "<title>" .. title_html .. "</title>\n"
      .. "<style>lyn-slot{display:contents}</style>\n"
      .. "</head>\n<body>\n"
      .. root_wrapped .. "\n"
      .. (scripts ~= "" and (scripts .. "\n") or "")
      .. "</body>\n</html>\n"

    local render_ms = fs.hrtime_ms() - t0
    local headers = {
      ["Content-Type"] = "text/html; charset=utf-8",
      ["Vary"] = "X-Lyn-Navigate",
    }
    if hot then
      headers["Server-Timing"] = string.format("lyn-compile;dur=%.2f, lyn-render;dur=%.2f", compile_ms, render_ms)
    end
    return Response.new(opts.force_status or snap.status or 200, headers, doc)
  end

  -- The middlewares of the layouts (outermost first) run before the page's own guards
  local outer = opts.inside_page and {} or route.layout_middlewares or {}
  return Attributes.run_named(outer, req, function()
    if opts.skip_attributes then return execute_render() end
    return Attributes.wrap_http(route.meta, true, req, execute_render, "page " .. tostring(route.path), outer)
  end)
end

-- inside_page: a page found out that there is nothing to show; the layouts' middlewares have run already.
function M.render_not_found(project, req, opts, inside_page)
  local nf = project:routes().not_found
  if nf then
    local nf_opts = {}
    for k, v in pairs(opts or {}) do nf_opts[k] = v end
    nf_opts.force_status = 404
    nf_opts.skip_attributes = true
    nf_opts.inside_page = inside_page
    return M.render(project, nf, {}, req, nf_opts)
  end
  return Response.html("<!doctype html><html><head><meta charset=\"utf-8\"><title>404 Not Found</title></head><body><h1>404 — Not Found</h1></body></html>", 404)
end

-- Render a standalone component (outside a multi-page app, e.g. `lynlua build` or single-file `lynlua serve`)
function M.render_component(component_fqn, props, opts)
  opts = opts or {}
  Page.reset(opts.path or "/")
  ComponentContext.reset("pe-0-")
  ComponentRegistry.reset_used()

  local body_html = Html.child(ComponentRegistry.render(component_fqn, props or {}))
  local snap = Page.snapshot()
  local comp_js = ComponentRegistry.used_js()
  local scripts = BrowserRuntime.scripts_for({
    runtime_path = opts.runtime_path or "/_lyn/lyn.js",
    component_js = comp_js,
    spa = opts.spa == true,
    hot = opts.hot == true,
    inline_runtime = opts.inline_runtime == true,
  })
  local metas = {
    '<meta charset="utf-8">',
    '<meta name="viewport" content="width=device-width, initial-scale=1">',
    '<meta name="lyn-rpc" content="' .. Html.escape(opts.rpc_path or "/_lyn/rpc") .. '">',
  }
  if opts.hot then
    metas[#metas + 1] = '<meta name="lyn-hmr" content="' .. Html.escape(opts.hmr_path or "/_lyn/hmr") .. '">'
  end
  if asks_for_permissions(comp_js) and Permissions.is_active() then
    metas[#metas + 1] = '<meta name="lyn-permissions" content="' .. Html.escape(json.encode(json.array(Permissions.effective_permissions()))) .. '">'
  end
  if snap.head and snap.head ~= "" then metas[#metas + 1] = snap.head end

  return "<!doctype html>\n<html lang=\"en\">\n<head>\n"
    .. table.concat(metas, "\n") .. "\n"
    .. "<title>" .. Html.escape(snap.title or opts.title or "Lyn App") .. "</title>\n"
    .. "</head>\n<body>\n"
    .. body_html .. "\n"
    .. (scripts ~= "" and (scripts .. "\n") or "")
    .. "</body>\n</html>\n"
end

return M
