-- The dev server over TCP: streams (hot reload and Live), slow readers, broken requests, and what happens when full.
-- It runs in this process, one step() at a time.
local T = require("harness")
local S = require("support")
local Sockets = require("sockets")
local Lyn = require("lyn")
local DevServer = require("lyn.http.dev_server")
local fs = require("lyn.util.fs")

local FILES = {
  ["ui/pages/index.lynl"] = "function HomePage()\n  return <h1>Home</h1>\nend\n",
  ["ui/pages/go.lynl"] = "-- @route('/go')\nfunction GoPage(next)\n  Page.redirect(next)\n  return <p>Go</p>\nend\n",
  ["ui/api/a.lynl"] = [[
-- @route('GET', '/api/large')
function api_large()
  return { text = ("x"):rep(6000000) }
end

-- @route('GET', '/api/go')
-- @param req request
function api_go(req)
  local Response = require("lyn.http.response")
  return Response.redirect(req:input("next", "/")):with_header("X-Next", req:input("next", "/"))
end
]],
}

-- fn(t): t.ask(request line and headers) = a connection, t.step(n), t.says(connection, text) = it came within 3 s,
-- t.server, t.app, t.dir
local function serving(fn)
  S.with_app(FILES, function(_, app, dir)
    local server = DevServer.new(app, { host = "127.0.0.1", port = 0, quiet = true, hmr_interval_ms = 0 })
    local port = server:bind()
    local t = { server = server, app = app, dir = dir }
    local open = {}
    function t.step(n) for _ = 1, n or 10 do server:step(5) end end
    function t.send(bytes)
      local connection = assert(Sockets.open("127.0.0.1", port, bytes))
      open[#open + 1] = connection
      t.step()
      return connection
    end
    function t.ask(method_and_path, ...)
      return t.send(method_and_path .. " HTTP/1.1\r\nHost: localhost:" .. port .. "\r\n"
        .. table.concat({ ... }, "\r\n") .. (... and "\r\n" or "") .. "\r\n")
    end
    function t.says(connection, text)
      local deadline = fs.hrtime_ms() + 3000
      local said
      repeat
        t.step(2)
        said = connection.read(0)
        if said:find(text, 1, true) then return said end
      until fs.hrtime_ms() > deadline
      error("never said " .. text .. ": " .. said:sub(1, 400), 2)
    end
    local ok, err = pcall(fn, t)
    for _, connection in ipairs(open) do connection.close() end
    server:stop()
    if not ok then error(err, 0) end
  end)
end

local SSE = "Accept: text/event-stream"

T.test("open pages are told of a changed file, and kept alive", function()
  serving(function(t)
    local page, other = t.ask("GET /_lyn/hmr", SSE), t.ask("GET /_lyn/hmr", SSE)
    local first = t.says(page, "data: {")
    T.contains(first, "text/event-stream")
    fs.write_file(t.dir .. "/ui/pages/index.lynl", "function HomePage()\n  return <h1>Changed home</h1>\nend\n")
    for _, stream in ipairs({ page, other }) do
      T.contains(t.says(stream, "\n\ndata: {"), "retry: 1000\ndata: {")
    end
    local news = page.read(0):match("\n\ndata: ({.-})\n\n")
    T.ok(news and not first:find(news, 1, true), "another fingerprint: " .. tostring(news))
    for _, client in pairs(t.server.sse_clients) do client.last_ping_ms = client.last_ping_ms - 15000 end
    t.says(page, ": ping")
    -- A tab that is closed is forgotten
    other.close()
    t.step()
    local left = 0
    for _ in pairs(t.server.sse_clients) do left = left + 1 end
    T.eq(left, 1)
  end)
end)

T.test("Live events reach the pages that read their channel, also what they missed", function()
  serving(function(t)
    local Live = Lyn.Live
    Lyn.Db.connect("sqlite::memory:")
    Live.channel("news", true)
    Live.channel("other", true)
    local first = Live.publish("news", { title = "before" }).id
    local news, both = t.ask("GET /_lyn/live?channels=news", SSE), t.ask("GET /_lyn/live?channels=other,%20news,news", SSE, "Last-Event-ID: " .. first)
    T.contains(t.says(news, "before"), "id: " .. first .. "\ndata: {")
    t.says(both, ": cursor " .. first)
    Live.publish("other", { title = "only for the second" })
    local last = Live.publish("news", { title = "for both" }).id
    T.contains(t.says(news, "for both"), "id: " .. last .. "\ndata: {")
    T.eq(news.read(0):find("only for the second", 1, true), nil)
    t.says(both, "for both")
    t.says(both, "only for the second")
    -- Without a stream: what is new since then, or nothing new
    local got = t.says(t.ask("GET /_lyn/live?channels=news&since=" .. first), "for both")
    T.eq(got:find("before", 1, true), nil)
    local etag = got:match("ETag: ([^\r]+)")
    T.contains(t.says(t.ask("GET /_lyn/live?channels=news&since=" .. last, "If-None-Match: " .. etag), "HTTP/1.1 "), "304")
    -- A page that missed many gets them all, each once
    for i = 1, 120 do Live.publish("news", { title = "missed " .. i .. "!" }) end
    local missed = t.says(t.ask("GET /_lyn/live?channels=news", SSE, "Last-Event-ID: " .. last), "missed 120!")
    T.eq(select(2, missed:gsub("missed %d+!", "")), 120)
    -- One that missed more than a stream begins with gets the first of them and no stream: it asks for the rest
    t.server.MAX_MISSED = 100
    local cut = t.ask("GET /_lyn/live?channels=news&since=1", SSE, "Last-Event-ID: " .. last)
    t.says(cut, "missed 100!")
    t.step()
    local first_part = cut.read(1)
    T.eq(cut.closed, true)
    T.eq(select(2, first_part:gsub("missed %d+!", "")), 100)
    local ids = {}
    for id in first_part:gmatch("id: (%d+)") do ids[#ids + 1] = id end
    local rest = t.says(t.ask("GET /_lyn/live?channels=news&since=" .. ids[#ids]), "missed 120!")
    T.eq(select(2, rest:gsub("missed %d+!", "")), 20)
    -- How many channels, and whose
    local many = {}
    for i = 1, 33 do many[i] = "c" .. i end
    for _, channels in ipairs({ "", "%20,", table.concat(many, ",") }) do
      T.contains(t.says(t.ask("GET /_lyn/live?channels=" .. channels, SSE), "channels"), "400 Bad Request")
      T.contains(t.says(t.ask("GET /_lyn/live?channels=" .. channels), "channels"), "400 Bad Request")
    end
    T.contains(t.says(t.ask("GET /_lyn/live?channels=secret", SSE), "secret"), "403 Forbidden")
  end)
end)

T.test("a Live stream ends when its user may no longer read the channel", function()
  serving(function(t)
    local allowed, behind = true, 0
    Lyn.Live.channel("room", function() return allowed end)
    t.app:use(function(_, next) behind = behind + 1 return next() end)
    local stream = t.ask("GET /_lyn/live?channels=room", SSE)
    t.says(stream, ": cursor")
    local function later() for _, client in pairs(t.server.live_sse_clients) do client.checked_ms = fs.hrtime_ms() - 15000 end end
    later()
    t.says(stream, ": ping")
    T.eq(stream.closed, false)
    local before = behind
    allowed = false
    later()
    t.step()
    stream.read(1)
    T.eq(stream.closed, true)
    T.ok(behind > before, "asked again behind the middlewares, which may know the user")
  end)
end)

T.test("who reads slowly gets everything and holds up nobody; who reads nothing is let go", function()
  serving(function(t)
    local slow = t.ask("GET /api/large")
    T.contains(t.says(t.ask("GET /"), "</h1>"), "200 OK")
    T.ok(next(t.server.writers), "the large answer is still on its way")
    local deadline = fs.hrtime_ms() + 20000
    local body
    repeat
      t.step(1)
      body = slow.read(0)
    until slow.closed or fs.hrtime_ms() > deadline
    T.ok(slow.closed and #body > 6000000, "the whole answer: " .. #body)
    T.eq(next(t.server.writers), nil)
    -- A stream nobody reads from is dropped with what it didn't take
    Lyn.Live.channel("news", true)
    local stream = t.ask("GET /_lyn/live?channels=news", SSE)
    for _ = 1, 40 do Lyn.Live.publish("news", { text = ("y"):rep(200000) }) end
    T.eq(next(t.server.live_sse_clients), nil)
    stream.close()
    -- An answer nobody takes is given up after a while
    t.ask("GET /api/large")
    for _, writer in pairs(t.server.writers) do writer.last_ms = writer.last_ms - DevServer.WRITE_IDLE_TIMEOUT_MS end
    t.step(1)
    T.eq(next(t.server.writers), nil)
  end)
end)

T.test("broken requests are refused, and the server goes on", function()
  serving(function(t)
    for request, status in pairs({
      ["GET / HTTP/1.1\nHost: localhost\n\n"] = "400",
      ["GET / HTTP/1.1\r\nHost: localhost\n\r\n"] = "400",
      ["GET\r\n\r\n"] = "400",
      ["\r\n\r\n\r\n"] = "400",
      ["GET / HTTP/1.1\r\nHost: localhost\r\nX: " .. ("x"):rep(DevServer.MAX_HEADER_BYTES)] = "431",
      ["GET / HTTP/1.1\r\nHost: localhost\r\nX: " .. ("x"):rep(DevServer.MAX_HEADER_BYTES) .. "\r\n\r\n"] = "431",
      ["POST / HTTP/1.1\r\nHost: localhost\r\nContent-Length: 999999999\r\n\r\n"] = "413",
    }) do
      T.contains(t.says(t.send(request), "HTTP/1.1 "), "HTTP/1.1 " .. status, request:sub(1, 40))
    end
    -- One that hangs up halfway is forgotten
    local gone = t.send("GET / HTTP/1.1\r\nHost: local")
    T.ok(next(t.server.pending_clients), "waits for the rest")
    gone.close()
    t.step()
    T.eq(next(t.server.pending_clients), nil)
    -- An error in the framework itself is a 500 for that request, and says nothing of its text
    local ServerRegistry = require("lyn.runtime.server_registry")
    local report, reported, handle = ServerRegistry.report, nil, t.app.handle
    ServerRegistry.report = function(err, where) reported = where .. ": " .. tostring(err) end
    t.app.handle = function() error("secret detail") end
    local ok, answer = pcall(function() return t.says(t.ask("GET /x"), "HTTP/1.1 ") end)
    ServerRegistry.report, t.app.handle = report, handle
    if not ok then error(answer, 0) end
    T.contains(answer, "500 Internal Server Error")
    T.eq(answer:find("secret detail", 1, true), nil)
    T.contains(reported, "GET /x: ")
    T.contains(reported, "secret detail")
    T.contains(t.says(t.ask("GET /"), "</h1>"), "200 OK")
  end)
end)

T.test("a redirect's address goes out in ASCII, one line, on this site", function()
  serving(function(t)
    for asked, sent in pairs({
      ["/%C4%AF/other.example"] = "/%C4%AF/other.example", ["%C4%8D%C4%8A"] = "/", ["/%C4%8D%C4%8A"] = "/%C4%8D%C4%8A",
      ["/a%0D%0AX-Evil:1"] = "/", ["/%FF?q=%C3%A9"] = "/%FF?q=%C3%A9", ["/x?a=1%26b=2%23c"] = "/x?a=1&b=2#c",
      ["https://other.example/%C4%8D"] = "/",
    }) do
      for _, path in ipairs({ "/go", "/api/go" }) do
        local answer = t.says(t.ask("GET " .. path .. "?next=" .. asked), "\r\n\r\n")
        local headers = answer:match("^(.-)\r\n\r\n")
        T.eq(select(2, headers:gsub("\nLocation: ", "")), 1, path)
        T.eq(headers:match("\nLocation: ([^\r\n]*)\r"), sent, path .. " " .. asked)
        T.eq(headers:find("\nX-Evil", 1, true) or headers:find("\n[^%w]"), nil, headers)
        -- (any other header keeps whole characters)
        if path == "/api/go" and asked == "/%C4%8D%C4%8A" then T.contains(headers, "X-Next: /čĊ") end
      end
    end
  end)
end)

T.test("a full server lets go of who has waited longest for nothing, or takes nobody more", function()
  serving(function(t)
    local most = DevServer.MAX_CONNECTIONS
    DevServer.MAX_CONNECTIONS = 2
    local ok, err = pcall(function()
      local first, second = t.send("GET / HTTP/1.1\r\n"), t.send("GET / HTTP/1.1\r\n")
      for _, client in pairs(t.server.pending_clients) do client.started_ms = client.started_ms - (client.fd % 2) end
      T.contains(t.says(t.ask("GET /"), "</h1>"), "200 OK")
      first.read(0)
      second.read(0)
      T.ok(first.closed ~= second.closed, "one of the two that say nothing was let go")
      ;(first.closed and second or first).close()
      t.step()
      t.says(t.ask("GET /_lyn/hmr", SSE), "data:")
      t.says(t.ask("GET /_lyn/hmr", SSE), "data:")
      local late = t.ask("GET /")
      T.eq(late.read(1), "")
      T.eq(late.closed, true)
    end)
    DevServer.MAX_CONNECTIONS = most
    if not ok then error(err, 0) end
  end)
end)

T.test("app:serve() is the same server", function()
  serving(function(t)
    local started
    local new = DevServer.new
    DevServer.new = function(app, opts)
      started = { app == t.app, opts.port }
      return { start = function() return "started" end }
    end
    local ok, answer = pcall(t.app.serve, t.app, { port = 1234 })
    DevServer.new = new
    T.eq(answer, "started", ok)
    T.eq(started[1], true)
    T.eq(started[2], 1234)
  end)
end)
