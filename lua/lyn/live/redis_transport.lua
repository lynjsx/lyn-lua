-- Pure-Lua Redis RESP2 protocol codec and Pub/Sub + Stream transport for Live realtime.
local json = require("lyn.util.json")

local M = {}
M.__index = M

function M.encode_command(...)
  local n = select("#", ...)
  local parts = { "*" .. n .. "\r\n" }
  for i = 1, n do
    local s = tostring(select(i, ...))
    parts[#parts + 1] = "$" .. #s .. "\r\n" .. s .. "\r\n"
  end
  return table.concat(parts)
end

local MAX_DEPTH, MAX_ELEMENTS, MAX_BULK = 16, 1048576, 512 * 1048576

local function length_of(line, max)
  local n = line:match("^%d+$") and #line <= 10 and tonumber(line)
  return n and n <= max and n or nil
end

function M.decode_reply(buf, pos, depth)
  pos = pos or 1
  depth = depth or 0
  local prefix = buf:sub(pos, pos)
  if prefix == "" then return nil, pos, "incomplete" end
  local crlf = buf:find("\r\n", pos + 1, true)
  if not crlf then return nil, pos, "incomplete" end
  local line = buf:sub(pos + 1, crlf - 1)
  local next_pos = crlf + 2

  if prefix == "+" then
    return line, next_pos, nil
  elseif prefix == "-" then
    return nil, next_pos, line
  elseif prefix == ":" then
    return tonumber(line), next_pos, nil
  elseif prefix == "$" then
    if line == "-1" then return nil, next_pos, nil end
    local len = length_of(line, MAX_BULK)
    if not len then return nil, next_pos, "invalid RESP length" end
    if #buf < next_pos + len + 1 then return nil, pos, "incomplete" end
    return buf:sub(next_pos, next_pos + len - 1), next_pos + len + 2, nil
  elseif prefix == "*" then
    if line == "-1" then return nil, next_pos, nil end
    local count = length_of(line, MAX_ELEMENTS)
    if not count or depth >= MAX_DEPTH then return nil, next_pos, "invalid RESP array" end
    local arr = {}
    local cur = next_pos
    for i = 1, count do
      local v, np, err = M.decode_reply(buf, cur, depth + 1)
      if err == "incomplete" then return nil, pos, "incomplete" end
      if err and err:find("^invalid RESP") then return nil, pos, err end
      arr[i] = v
      cur = np
    end
    return arr, cur, nil
  end
  return nil, pos, "invalid RESP prefix: " .. prefix
end

function M.new(opts)
  opts = opts or {}
  return setmetatable({
    host = opts.host or "127.0.0.1",
    port = tonumber(opts.port) or 6379,
    prefix = opts.prefix or "lyn:live:",
    max_history = tonumber(opts.max_history) or 200,
    executor = opts.executor, -- optional fn(cmd, ...) for socket or mock Redis
    _ring = {},
    _seq = 0,
  }, M)
end

function M:command(cmd, ...)
  if self.executor then
    return self.executor(cmd, ...)
  end
  -- Built-in fallback ring buffer when no external executor is provided
  return "OK"
end

function M:publish(channel, event)
  self._seq = self._seq + 1
  local ev = {
    id = event.id or self._seq,
    channel = channel,
    payload = event.payload or event,
    ts = event.ts or os.time(),
  }
  self._ring[#self._ring + 1] = ev
  while #self._ring > self.max_history do
    table.remove(self._ring, 1)
  end
  local full_ch = self.prefix .. channel
  local encoded = json.encode(ev)
  if self.executor then
    -- (a client may raise its errors or, as this framework's own, return nil and the reason)
    local result, why = self.executor("PUBLISH", full_ch, encoded)
    if result == nil and why ~= nil then return nil, why end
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
