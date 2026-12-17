-- JSON & multipart HTTP endpoint dispatcher with path/query/body/file coercion & error formatting.
local ServerRegistry = require("lyn.runtime.server_registry")
local Attributes = require("lyn.http.attributes")
local Response = require("lyn.http.response")
local RpcError = require("lyn.runtime.rpc_error")
local UploadedFile = require("lyn.http.uploaded_file")
local Security = require("lyn.http.security")
local json = require("lyn.util.json")
local str = require("lyn.util.str")

local M = {}

local function coerce_value(raw, p)
  local t = (p.type or "mixed"):lower()
  -- An empty value ("?n=") of an optional typed parameter counts as absent: its default, or nil
  local typed = t ~= "mixed" and t ~= "string" and t ~= "any"
  if raw == nil or json.is_null(raw) or (raw == "" and typed and (p.optional or p.nullable or p.has_default)) then
    if p.has_default then return p.default end
    return nil
  end
  if t == "int" or t == "integer" then
    local n = str.integer(raw)
    if not n then RpcError.raise("Parameter '" .. p.name .. "' must be an integer", 422) end
    return n
  elseif t == "float" or t == "number" then
    local n = str.decimal(raw)
    if not n then RpcError.raise("Parameter '" .. p.name .. "' must be a number", 422) end
    return n
  elseif t == "bool" or t == "boolean" then
    if type(raw) == "boolean" then return raw end
    local low = tostring(raw):lower()
    if low == "1" or low == "true" or low == "yes" or low == "on" then return true end
    if low == "0" or low == "false" or low == "no" or low == "off" or low == "" then return false end
    return true
  elseif t == "string" then
    return tostring(raw)
  elseif t == "table" or t == "array" then
    if type(raw) == "table" then return raw end
    local dec, err = json.decode(tostring(raw))
    if not err and type(dec) == "table" then return dec end
    return {}
  end
  return raw
end

-- CSRF for endpoints (H-07): unsafe methods from another site are refused before the handler runs, whatever the
-- Content-Type (form, multipart and text/plain need no preflight). Same-origin requests, Sec-Fetch-Site: none,
-- Bearer-only requests without cookies, origins in Security.allow_origins() and a valid X-CSRF-Token pass.
-- @csrf(false) on the endpoint turns the check off (public cross-origin APIs).
function M.csrf_check(ep, req)
  if ep and ep.meta and ep.meta.csrf == false then return nil end
  local refusal = Security.csrf_refusal(req)
  if not refusal then return nil end
  local tok = req:header("x-csrf-token")
  if tok and tok ~= "" and require("lyn.auth.session").verify_csrf(tok) then return nil end
  return Response.json({ ok = false, error = refusal }, 403)
end

function M.dispatch(ep, route_params, req)
  local sym = ServerRegistry.get_symbol(ep.fn)
  if not sym then
    return Response.json({ ok = false, error = "Endpoint handler not loaded: " .. tostring(ep.fn) }, 500)
  end
  local refused = M.csrf_check(ep, req)
  if refused then return refused end

  return Attributes.wrap_http(ep.meta, false, req, function()
    local jbody = req:json() or {}
    local bound = {}
    local params = ep.params or sym.params or {}
    local placeholder_set = {}
    for _, ph in ipairs(ep.placeholders or {}) do placeholder_set[ph] = true end

    local ok, res = pcall(function()
      for i, p in ipairs(params) do
        if p.is_request then
          bound[i] = req
        elseif p.is_upload then
          local f = req.files[p.name]
          if not f and next(req.files) ~= nil then
            -- Fallback to first uploaded file if field name differs
            local _, first_f = next(req.files)
            f = first_f
          end
          if not f then
            if p.nullable or p.optional then
              bound[i] = nil
            else
              RpcError.raise("Missing uploaded file '" .. p.name .. "'", 422, { errors = { [p.name] = { "File is required" } } })
            end
          else
            bound[i] = f
          end
        elseif placeholder_set[p.name] then
          bound[i] = coerce_value(route_params[p.name], p)
        elseif ep.takes_body then
          local raw = jbody[p.name]
          if raw == nil then raw = req.form[p.name] end
          if raw == nil then raw = req.query[p.name] end
          bound[i] = coerce_value(raw, p)
        else
          local raw = req.query[p.name]
          if raw == nil then raw = jbody[p.name] end
          bound[i] = coerce_value(raw, p)
        end
      end
      return sym.fn(unpack(bound, 1, #params))
    end)

    if not ok then
      if RpcError.is_error(res) then
        local payload = { ok = false, error = res.message }
        if res.data ~= nil then
          if type(res.data) == "table" and res.data.errors then
            payload.errors = res.data.errors
          else
            payload.data = res.data
          end
        end
        return Response.json(payload, res.status)
      end
      error(res, 0)
    end

    if Response.is_response(res) then
      return res
    end
    return Response.json(res, 200)
  end, ep.method .. " " .. ep.path)
end

return M
