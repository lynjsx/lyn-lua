-- Per-request reactive Page metadata (title, meta, head, path, status, redirect, not_found).
local str = require("lyn.util.str")

local M = {}

local state = {
  title = nil,
  head_parts = {},
  metas = {},
  status = 200,
  path = "/",
  redirect_url = nil,
  redirect_status = 302,
  not_found = false,
}

function M.reset(path)
  state = {
    title = nil,
    head_parts = {},
    metas = {},
    status = 200,
    path = path or "/",
    redirect_url = nil,
    redirect_status = 302,
    not_found = false,
  }
end

function M.title(t)
  if t ~= nil then state.title = tostring(t) end
  return state.title
end

function M.meta(name, content)
  state.metas[tostring(name)] = tostring(content or "")
end

function M.head(html)
  if html and html ~= "" then
    state.head_parts[#state.head_parts + 1] = tostring(html)
  end
end

function M.path(p)
  if p ~= nil then state.path = tostring(p) end
  return state.path
end

function M.status(code)
  if code ~= nil then state.status = tonumber(code) or 200 end
  return state.status
end

-- Redirect to a local path. Absolute URLs to other hosts are refused (sent to "/") unless the host is in
-- Security.allow_redirect_hosts(); use Page.redirect_external(url) to leave the site on purpose (H-09).
function M.redirect(url, status)
  state.redirect_url = tostring(url)
  state.redirect_status = tonumber(status) or 302
  error({ is_lyn_redirect = true, url = state.redirect_url, status = state.redirect_status }, 0)
end

function M.redirect_external(url, status)
  state.redirect_url = tostring(url)
  state.redirect_status = tonumber(status) or 302
  error({ is_lyn_redirect = true, external = true, url = state.redirect_url, status = state.redirect_status }, 0)
end

function M.not_found()
  state.not_found = true
  state.status = 404
  error({ is_lyn_not_found = true }, 0)
end

function M.is_redirect_signal(e)
  return type(e) == "table" and e.is_lyn_redirect == true
end

function M.is_not_found_signal(e)
  return type(e) == "table" and e.is_lyn_not_found == true
end

function M.render_head()
  local out = {}
  local mkeys = str.keys(state.metas)
  table.sort(mkeys)
  for _, k in ipairs(mkeys) do
    out[#out + 1] = '<meta name="' .. str.escape_html(k) .. '" content="' .. str.escape_html(state.metas[k]) .. '">'
  end
  for _, h in ipairs(state.head_parts) do
    out[#out + 1] = h
  end
  return table.concat(out, "\n")
end

function M.snapshot()
  return {
    title = state.title,
    status = state.status,
    path = state.path,
    head = M.render_head(),
  }
end

return M
