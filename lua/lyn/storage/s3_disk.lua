-- Pure-Lua AWS S3 / R2 / MinIO storage disk with AWS SigV4 signing, presigned URLs,
-- ListObjectsV2 pagination, and injectable HTTP sender for offline testing.
local crypto = require("lyn.util.crypto")
local str = require("lyn.util.str")
local Outbound = require("lyn.http.outbound")

local M = {}
M.__index = M

local function aws_encode(s, keep_slash)
  return (tostring(s):gsub("([^A-Za-z0-9%-%._~])", function(c)
    if keep_slash and c == "/" then return "/" end
    return string.format("%%%02X", string.byte(c))
  end))
end

local function signing_key(secret, date_stamp, region, service)
  local k_date = crypto.hmac_sha256_raw("AWS4" .. secret, date_stamp)
  local k_region = crypto.hmac_sha256_raw(k_date, region)
  local k_service = crypto.hmac_sha256_raw(k_region, service)
  return crypto.hmac_sha256_raw(k_service, "aws4_request")
end

local function build_canonical_query(params)
  local keys = {}
  for k in pairs(params or {}) do keys[#keys + 1] = k end
  table.sort(keys)
  local parts = {}
  for _, k in ipairs(keys) do
    parts[#parts + 1] = aws_encode(k, false) .. "=" .. aws_encode(params[k], false)
  end
  return table.concat(parts, "&")
end

function M.new(opts)
  opts = opts or {}
  local bucket = assert(opts.bucket, "S3Disk requires bucket")
  local region = opts.region or "us-east-1"
  local endpoint = opts.endpoint or ("https://s3." .. region .. ".amazonaws.com")
  endpoint = endpoint:gsub("/+$", "")
  return setmetatable({
    bucket = bucket,
    region = region,
    endpoint = endpoint,
    access_key = opts.access_key or opts.key or "",
    secret_key = opts.secret_key or opts.secret or "",
    session_token = opts.session_token,
    path_style = opts.path_style ~= false,
    prefix = (opts.prefix or ""):gsub("^/+", ""):gsub("/+$", ""),
    sender = opts.sender,
    clock = opts.clock or os.time,
  }, M)
end

-- Object keys can't step out of the configured prefix or be rewritten by a proxy (H-30): no empty, "." or ".."
-- segments, backslashes or control characters.
function M.check_key(key)
  local k = tostring(key or "")
  if k:find("[%z\1-\31\127\\]") then error("Invalid storage key (control character or backslash): " .. k:gsub("%c", "?"), 0) end
  local trimmed = k:gsub("^/+", "")
  if trimmed == "" then error("Invalid storage key: empty", 0) end
  for seg in (trimmed .. "/"):gmatch("([^/]*)/") do
    if seg == "" or seg == "." or seg == ".." then
      error("Invalid storage key (empty, '.' or '..' segment): " .. k, 0)
    end
  end
  return trimmed
end

function M:_full_key(key)
  local k = M.check_key(key)
  if self.prefix ~= "" then
    return self.prefix .. "/" .. k
  end
  return k
end

function M:_endpoint_parts(key)
  local scheme, host = self.endpoint:match("^(https?)://([^/]+)")
  local obj_path
  if self.path_style then
    obj_path = "/" .. self.bucket .. (key and key ~= "" and ("/" .. aws_encode(key, true)) or "")
  else
    host = self.bucket .. "." .. host
    obj_path = "/" .. (key and key ~= "" and aws_encode(key, true) or "")
  end
  return scheme or "https", host, obj_path
end

function M:_send(method, key, query_params, body, extra_headers)
  local scheme, host, obj_path = self:_endpoint_parts(key)
  local now = self.clock()
  local amz_date = os.date("!%Y%m%dT%H%M%SZ", now)
  local date_stamp = os.date("!%Y%m%d", now)
  body = body or ""
  local payload_hash = crypto.sha256(body)
  local canon_query = build_canonical_query(query_params)

  local hdrs = {
    host = host,
    ["x-amz-content-sha256"] = payload_hash,
    ["x-amz-date"] = amz_date,
  }
  if self.session_token then hdrs["x-amz-security-token"] = self.session_token end
  if extra_headers then
    for k, v in pairs(extra_headers) do hdrs[k:lower()] = tostring(v) end
  end

  local sorted_keys = {}
  for k in pairs(hdrs) do sorted_keys[#sorted_keys + 1] = k end
  table.sort(sorted_keys)
  local canon_hdrs, signed_list = {}, {}
  for _, k in ipairs(sorted_keys) do
    canon_hdrs[#canon_hdrs + 1] = k .. ":" .. str.trim(hdrs[k]) .. "\n"
    signed_list[#signed_list + 1] = k
  end
  local signed_headers = table.concat(signed_list, ";")

  local canonical_request = table.concat({
    method,
    obj_path,
    canon_query,
    table.concat(canon_hdrs),
    signed_headers,
    payload_hash,
  }, "\n")

  local scope = date_stamp .. "/" .. self.region .. "/s3/aws4_request"
  local string_to_sign = table.concat({
    "AWS4-HMAC-SHA256",
    amz_date,
    scope,
    crypto.sha256(canonical_request),
  }, "\n")

  local k_sign = signing_key(self.secret_key, date_stamp, self.region, "s3")
  local signature = crypto.hmac_sha256(k_sign, string_to_sign)

  local req_headers = {}
  for k, v in pairs(hdrs) do req_headers[k] = v end
  req_headers["authorization"] = string.format(
    "AWS4-HMAC-SHA256 Credential=%s/%s, SignedHeaders=%s, Signature=%s",
    self.access_key, scope, signed_headers, signature
  )

  local url = scheme .. "://" .. host .. obj_path .. (canon_query ~= "" and ("?" .. canon_query) or "")
  if self.sender then
    return self.sender(method, url, req_headers, body)
  end
  return Outbound.request(method, url, { headers = req_headers, body = body })
end

function M:put(path, content, content_type)
  local k = self:_full_key(path)
  local hdrs = content_type and { ["content-type"] = content_type } or nil
  local res = self:_send("PUT", k, nil, tostring(content or ""), hdrs)
  if not res or (res.status or 500) >= 300 then
    error("S3 PUT failed: HTTP " .. tostring(res and res.status))
  end
  return true
end

function M:get(path)
  local res = self:_send("GET", self:_full_key(path))
  if not res or res.status == 404 then return nil end
  if res.status >= 300 then error("S3 GET failed: HTTP " .. tostring(res.status)) end
  return res.body
end

function M:exists(path)
  local res = self:_send("HEAD", self:_full_key(path))
  return res ~= nil and res.status >= 200 and res.status < 300
end

function M:delete(path)
  local res = self:_send("DELETE", self:_full_key(path))
  return res ~= nil and res.status < 300
end

function M:size(path)
  local res = self:_send("HEAD", self:_full_key(path))
  if not res or res.status >= 300 then return nil end
  for k, v in pairs(res.headers or {}) do
    if k:lower() == "content-length" then return tonumber(v) end
  end
  return nil
end

function M:files(prefix)
  local out = {}
  local full_prefix
  if prefix == nil or tostring(prefix):gsub("^/+", "") == "" then
    full_prefix = self.prefix ~= "" and (self.prefix .. "/") or ""
  else
    -- a listing prefix may end with "/" ("photos/"): check it without the trailing slash
    local p = tostring(prefix)
    full_prefix = self:_full_key((p:gsub("/+$", ""))) .. (p:match("/$") and "/" or "")
  end
  local token = nil
  for _ = 1, 100 do
    local q = { ["list-type"] = "2" }
    if full_prefix ~= "" then q.prefix = full_prefix end
    if token then q["continuation-token"] = token end
    local res = self:_send("GET", "", q)
    if not res or res.status >= 300 then break end
    local xml = res.body or ""
    for key in xml:gmatch("<Key>(.-)</Key>") do
      local k = str.decode_html_entities(key)
      if self.prefix ~= "" and str.starts_with(k, self.prefix .. "/") then
        k = k:sub(#self.prefix + 2)
      end
      out[#out + 1] = k
    end
    local trunc = xml:match("<IsTruncated>(.-)</IsTruncated>")
    token = xml:match("<NextContinuationToken>(.-)</NextContinuationToken>")
    if trunc ~= "true" or not token or token == "" then break end
  end
  return out
end

function M:url(path)
  local scheme, host, obj_path = self:_endpoint_parts(self:_full_key(path))
  return scheme .. "://" .. host .. obj_path
end

function M:temporary_url(path, ttl_seconds, method)
  method = (method or "GET"):upper()
  local ttl = math.max(1, math.min(604800, tonumber(ttl_seconds) or 300))
  local scheme, host, obj_path = self:_endpoint_parts(self:_full_key(path))
  local now = self.clock()
  local amz_date = os.date("!%Y%m%dT%H%M%SZ", now)
  local date_stamp = os.date("!%Y%m%d", now)
  local scope = date_stamp .. "/" .. self.region .. "/s3/aws4_request"

  local params = {
    ["X-Amz-Algorithm"] = "AWS4-HMAC-SHA256",
    ["X-Amz-Credential"] = self.access_key .. "/" .. scope,
    ["X-Amz-Date"] = amz_date,
    ["X-Amz-Expires"] = tostring(ttl),
    ["X-Amz-SignedHeaders"] = "host",
  }
  if self.session_token then params["X-Amz-Security-Token"] = self.session_token end

  local canon_query = build_canonical_query(params)
  local canonical_request = table.concat({
    method,
    obj_path,
    canon_query,
    "host:" .. host .. "\n",
    "host",
    "UNSIGNED-PAYLOAD",
  }, "\n")
  local string_to_sign = table.concat({
    "AWS4-HMAC-SHA256",
    amz_date,
    scope,
    crypto.sha256(canonical_request),
  }, "\n")
  local k_sign = signing_key(self.secret_key, date_stamp, self.region, "s3")
  local sig = crypto.hmac_sha256(k_sign, string_to_sign)

  return scheme .. "://" .. host .. obj_path .. "?" .. canon_query .. "&X-Amz-Signature=" .. sig
end

return M
