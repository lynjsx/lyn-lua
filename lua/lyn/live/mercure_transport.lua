-- Pure-Lua Mercure Hub transport with HS256 JWT signing/verification,
-- topic publishing, subscriber token minting, and local history ring buffer.
local crypto = require("lyn.util.crypto")
local json = require("lyn.util.json")
local str = require("lyn.util.str")
local Outbound = require("lyn.http.outbound")

local M = {}
M.__index = M

function M.sign_jwt(claims, secret)
  local header = crypto.base64url_encode(json.encode({ alg = "HS256", typ = "JWT" }))
  local payload = crypto.base64url_encode(json.encode(claims))
  local signing_input = header .. "." .. payload
  local sig = crypto.base64url_encode(crypto.hmac_sha256_raw(secret, signing_input))
  return signing_input .. "." .. sig
end

function M.verify_jwt(token, secret)
  if type(token) ~= "string" then return nil, "Missing JWT" end
  local h, p, s = token:match("^([A-Za-z0-9_%-]+)%.([A-Za-z0-9_%-]+)%.([A-Za-z0-9_%-]+)$")
  if not h or not p or not s then return nil, "Malformed JWT" end
  local expected = crypto.base64url_encode(crypto.hmac_sha256_raw(secret, h .. "." .. p))
  if not crypto.timing_safe_equal(s, expected) then return nil, "Invalid JWT signature" end
  local raw = crypto.base64url_decode(p)
  if not raw then return nil, "Invalid JWT payload encoding" end
  local claims, err = json.decode(raw)
  if err or type(claims) ~= "table" then return nil, "Invalid JWT claims" end
  if claims.exp ~= nil and (type(claims.exp) ~= "number" or claims.exp < os.time()) then return nil, "JWT expired" end
  return claims, nil
end

local DEV_SECRET = "lyn-mercure-secret"

-- Updates are published as private ones (the hub then only sends them to subscribers whose token lists the topic);
-- `private = false` publishes to everyone who asks the hub for the topic, whatever the channel guards say.
function M.new(opts)
  opts = opts or {}
  for _, k in ipairs({ "publisher_secret", "subscriber_secret" }) do
    local secret = opts[k] or opts.jwt_secret
    -- The development secret is in the source code: anyone could mint tokens for every channel with it.
    if require("lyn.config.env").is_production() and (type(secret) ~= "string" or secret == DEV_SECRET or #secret < 32) then
      error("MercureTransport: set " .. k .. " (or jwt_secret) to a random value of at least 32 bytes in production", 2)
    end
  end
  return setmetatable({
    private_updates = opts.private ~= false,
    hub_url = opts.hub_url or "http://127.0.0.1:3000/.well-known/mercure",
    public_url = opts.public_url or opts.hub_url or "http://127.0.0.1:3000/.well-known/mercure",
    publisher_secret = opts.publisher_secret or opts.jwt_secret or DEV_SECRET,
    subscriber_secret = opts.subscriber_secret or opts.jwt_secret or DEV_SECRET,
    topic_prefix = opts.topic_prefix or "https://lyn.local/live/",
    sender = opts.sender,
    _ring = {},
    _seq = 0,
  }, M)
end

function M:topic(channel)
  return self.topic_prefix .. tostring(channel)
end

function M:publisher_token(topics)
  return M.sign_jwt({
    mercure = { publish = topics or { "*" } },
    exp = os.time() + 120,
  }, self.publisher_secret)
end

function M:subscriber_token(channels, ttl)
  local topics = {}
  for i, c in ipairs(channels or {}) do topics[i] = self:topic(c) end
  return M.sign_jwt({
    mercure = { subscribe = topics },
    exp = os.time() + (tonumber(ttl) or 300),
  }, self.subscriber_secret)
end

function M:connection_for(channels)
  local topics = {}
  for i, c in ipairs(channels or {}) do topics[i] = self:topic(c) end
  return {
    transport = "mercure",
    hub = self.public_url,
    topics = topics,
    token = self:subscriber_token(channels, 300),
  }
end

-- Returns the event, and why the hub didn't take it
function M:publish(channel, event)
  self._seq = self._seq + 1
  local ev = {
    id = event.id or self._seq,
    channel = channel,
    payload = event.payload or event,
    ts = event.ts or os.time(),
  }
  self._ring[#self._ring + 1] = ev
  if #self._ring > 200 then table.remove(self._ring, 1) end

  local body = str.build_query({
    topic = self:topic(channel),
    data = json.encode(ev),
    id = tostring(ev.id),
    private = self.private_updates and "on" or nil,
  })
  local headers = {
    ["Authorization"] = "Bearer " .. self:publisher_token({ self:topic(channel) }),
    ["Content-Type"] = "application/x-www-form-urlencoded",
  }
  if self.sender then
    self.sender("POST", self.hub_url, headers, body)
  elseif self.hub_url:match("^https?://") and not self.hub_url:find("127.0.0.1:3000", 1, true) then
    local ok, res, why = pcall(Outbound.request, "POST", self.hub_url, { headers = headers, body = body })
    if not ok or not res then return ev, tostring(ok and why or res) end
    if (tonumber(res.status) or 0) >= 300 then return ev, "The hub answered HTTP " .. tostring(res.status) end
  end
  return ev
end

function M:since(channels, cursor, limit)
  cursor = tonumber(cursor) or 0
  limit = tonumber(limit) or 50
  local wanted = {}
  for _, c in ipairs(channels or {}) do wanted[c] = true end
  local out = json.array({})
  local max_id = cursor
  for _, ev in ipairs(self._ring) do
    if wanted[ev.channel] and ev.id > cursor then
      out[#out + 1] = ev
      if ev.id > max_id then max_id = ev.id end
      if #out >= limit then break end
    end
  end
  return { cursor = max_id, events = out }
end

return M
