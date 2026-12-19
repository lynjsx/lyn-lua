-- Stateful HTTP & RPC AppTester with cookie jar and acting_as() user switching.
local Request = require("lyn.http.request")
local TestResponse = require("lyn.testing.test_response")
local Auth = require("lyn.auth.auth")
local Session = require("lyn.auth.session")
local json = require("lyn.util.json")

local M = {}
M.__index = M

function M.new(app)
  return setmetatable({
    app = app,
    cookies = {},
    default_headers = { Host = "localhost:8000" },
  }, M)
end

function M:_cookie_header()
  local parts = {}
  for k, v in pairs(self.cookies) do
    parts[#parts + 1] = k .. "=" .. v
  end
  return table.concat(parts, "; ")
end

function M:_capture_cookies(res)
  for _, raw in ipairs(res.cookies or {}) do
    local name, val = raw:match("^([^=]+)=([^;]*)")
    if name then
      if val == "" or raw:find("Max%-Age=0") then
        self.cookies[name] = nil
      else
        self.cookies[name] = val
      end
    end
  end
end

function M:request(method, uri, opts)
  opts = opts or {}
  local hdrs = {}
  for k, v in pairs(self.default_headers) do hdrs[k] = v end
  for k, v in pairs(opts.headers or {}) do hdrs[k] = v end
  local ch = self:_cookie_header()
  if ch ~= "" and not hdrs.Cookie and not hdrs.cookie then
    hdrs.Cookie = ch
  end
  local req = Request.new({
    method = method,
    uri = uri,
    headers = hdrs,
    body = opts.body or "",
    ip = opts.ip or "127.0.0.1",
    raw_peer = opts.raw_peer or opts.ip or "127.0.0.1",
  })
  local res = self.app:handle(req)
  self:_capture_cookies(res)
  return TestResponse.new(res)
end

function M:get(uri, headers)
  return self:request("GET", uri, { headers = headers })
end

function M:post(uri, body, headers)
  local hdrs = {}
  for k, v in pairs(headers or {}) do hdrs[k] = v end
  local raw = body
  if type(body) == "table" then
    raw = json.encode(body)
    hdrs["Content-Type"] = hdrs["Content-Type"] or "application/json"
  end
  return self:request("POST", uri, { body = raw or "", headers = hdrs })
end

function M:put(uri, body, headers) return self:_send("PUT", uri, body, headers) end
function M:patch(uri, body, headers) return self:_send("PATCH", uri, body, headers) end

function M:_send(method, uri, body, headers)
  local hdrs = {}
  for k, v in pairs(headers or {}) do hdrs[k] = v end
  if type(body) == "table" then
    body = json.encode(body)
    hdrs["Content-Type"] = hdrs["Content-Type"] or "application/json"
  end
  return self:request(method, uri, { body = body or "", headers = hdrs })
end

-- Posts a form with files, as a browser does (multipart/form-data). files: { field = file or { file, file } }, where
-- a file is UploadedFile.fake(name, bytes, mime_type) or { name =, content =, type = }; fields: { name = value }.
function M:upload(uri, files, fields, headers)
  local UploadedFile = require("lyn.http.uploaded_file")
  local boundary = "----LynTest" .. require("lyn.util.crypto").random_hex(16)
  local parts = {}
  local function word(v) -- inside the quotes of a Content-Disposition header, as browsers write it
    return (tostring(v):gsub('"', "%%22"):gsub("\r", "%%0D"):gsub("\n", "%%0A"))
  end
  local function sorted(t)
    local keys = require("lyn.util.str").keys(t or {})
    table.sort(keys)
    return keys
  end
  for _, name in ipairs(sorted(fields)) do
    parts[#parts + 1] = "--" .. boundary .. '\r\nContent-Disposition: form-data; name="' .. word(name) .. '"\r\n\r\n'
      .. tostring(fields[name]) .. "\r\n"
  end
  for _, field in ipairs(sorted(files)) do
    local entry = files[field]
    local many = type(entry) == "table" and not UploadedFile.is_upload(entry) and entry[1] ~= nil
    local name = many and field:sub(-2) ~= "[]" and field .. "[]" or field
    for _, file in ipairs(many and entry or { entry }) do
      if not UploadedFile.is_upload(file) then
        if type(file) ~= "table" or type(file.name) ~= "string" then
          error("upload: '" .. field .. "' is UploadedFile.fake(name, bytes, mime_type) or { name =, content =, type = }", 2)
        end
        file = UploadedFile.fake(file.name, file.content, file.type)
      end
      parts[#parts + 1] = "--" .. boundary .. '\r\nContent-Disposition: form-data; name="' .. word(name) .. '"; filename="'
        .. word(file.name) .. '"\r\nContent-Type: ' .. word(file.mime_type) .. "\r\n\r\n" .. file:contents() .. "\r\n"
    end
  end
  parts[#parts + 1] = "--" .. boundary .. "--\r\n"
  local hdrs = { ["Content-Type"] = "multipart/form-data; boundary=" .. boundary }
  for k, v in pairs(headers or {}) do hdrs[k] = v end
  return self:request("POST", uri, { body = table.concat(parts), headers = hdrs })
end

-- What a page that watches `channels` (a name or a list) is told since the event number `since`: a TestResponse
-- (403 when this user may not listen).
function M:live(channels, since)
  local list = type(channels) == "table" and channels or { channels }
  local url = require("lyn.util.str").url_encode(table.concat(list, ","))
  return self:get((self.app.live_path or "/_lyn/live") .. "?channels=" .. url .. "&since=" .. string.format("%.0f", since or 0))
end

-- The events themselves, oldest first, and the number to pass as `since` next time.
function M:live_events(channels, since)
  local data = self:live(channels, since):assert_ok():json()
  return data.events or {}, data.cursor
end

-- Opens `uri` in the test browser, with this tester's cookies, and runs JavaScript in it (see BrowserSession).
-- Returns { text, url, status }; raises when the script fails.
function M:browser(uri, js)
  local ok, info = require("lyn.testing.browser_session").new(self.app, self):visit_and_run(uri, js)
  if not ok then error("browser " .. tostring(uri) .. ": " .. tostring(info), 2) end
  return info
end

function M:delete(uri, body, headers)
  local hdrs = {}
  for k, v in pairs(headers or {}) do hdrs[k] = v end
  local raw = type(body) == "table" and json.encode(body) or (body or "")
  if type(body) == "table" then hdrs["Content-Type"] = hdrs["Content-Type"] or "application/json" end
  return self:request("DELETE", uri, { body = raw, headers = hdrs })
end

function M:rpc(fn_name, args, headers)
  local hdrs = {
    ["Content-Type"] = "application/json",
    ["X-Lyn-Rpc"] = "1",
    ["Origin"] = "http://localhost:8000",
    ["Sec-Fetch-Site"] = "same-origin",
  }
  for k, v in pairs(headers or {}) do hdrs[k] = v end
  return self:request("POST", self.app.rpc_path or "/_lyn/rpc", {
    headers = hdrs,
    body = json.encode({ fn = fn_name, args = args or {} }),
  })
end

function M:acting_as(user)
  -- Establish a real signed session cookie for this user
  local req = Request.new({ method = "GET", uri = "/", headers = { Host = "localhost:8000" } })
  Session.start_from_request(req)
  Auth.login(user)
  local dummy = require("lyn.http.response").new(200, {}, "")
  dummy = Session.attach_cookie(dummy, req)
  self:_capture_cookies(dummy)
  return self
end

function M:clear_cookies()
  self.cookies = {}
  return self
end

return M
