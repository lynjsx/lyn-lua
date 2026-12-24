-- Live events: their numbers over restarts and new databases, what a page starts with, and events of transactions on
-- one or two connections.
local T = require("harness")
local S = require("support")
local AppTester = require("lyn.testing.app_tester")
local Lyn = require("lyn")
local fs = require("lyn.util.fs")
local json = require("lyn.util.json")
local Db, Live, Queue = Lyn.Db, Lyn.Live, Lyn.Queue

-- fn() with two empty databases, "default" and "other", that each have a table notes; live events are kept in `kept`
local function with_two(kept, fn)
  Lyn.reset_all()
  local dir = fs.mkdtemp("lyn-live")
  Db.connect("sqlite:" .. dir .. "/a.sqlite")
  Db.connect("sqlite:" .. dir .. "/b.sqlite", { name = "other" })
  for _, name in ipairs({ "default", "other" }) do Db.execute("CREATE TABLE notes (id INTEGER PRIMARY KEY, n INTEGER)", nil, name) end
  Live.watch("notes")
  Live.use_connection(kept)
  fn(dir)
  Lyn.reset_all()
end

local function heard(channel, since) return Live.since({ channel or "table:notes" }, since or 0, 100).events end
local function write(connection) Db.table("notes", connection):insert({ n = 1 }) end
local function undone(connection, fn)
  T.err(function() Db.transaction(function() fn() error("undo", 0) end, connection) end, "undo")
end

T.test("live events: a write on any connection is heard where pages listen, after its COMMIT", function()
  for _, kept in ipairs({ "default", "other" }) do
    local written = kept == "default" and "other" or "default"
    with_two(kept, function()
      write(written)
      T.same(#heard(), 1, "at once")
      write(kept)
      T.same(#heard(), 2)
      Db.transaction(function()
        write(written)
        T.same(#heard(), 2, "not before the COMMIT")
      end, written)
      T.same(#heard(), 3)
      undone(written, function() write(written) end)
      T.same(#heard(), 3, "nothing happened")
      T.same(require("lyn.db.schema").has_table("_lyn_live_events", written), false, "events are kept in one place")

      -- A transaction where the events are kept has nothing to do with a write elsewhere: undone, it takes no event along
      undone(kept, function()
        write(written)
        write(kept)
        T.same(#heard(), 3)
      end)
      T.same(#heard(), 4, "of the write that stayed")
      Db.transaction(function() write(written) end, kept)
      T.same(#heard(), 5)
      -- (the same when only an inner part is undone)
      Db.transaction(function() undone(kept, function() write(written) end) end, kept)
      T.same(#heard(), 6)
    end)
  end
end)

T.test("live events: Live.publish waits for every open transaction, and is dropped with any of them", function()
  with_two("other", function()
    local pending
    Db.transaction(function() pending = Live.publish("news", { n = 1 }) end)
    T.same(pending.pending, true)
    T.same(#heard("news"), 1)
    undone(nil, function() Live.publish("news", { n = 2 }) end)
    T.same(#heard("news"), 1, "the default connection's was undone")
    for _, order in ipairs({ { nil, "other" }, { "other", nil } }) do
      undone(order[1], function() Db.transaction(function() Live.publish("news", {}) end, order[2]) end)
      pcall(Db.transaction, function() undone(order[2], function() Live.publish("news", {}) end) end, order[1])
    end
    T.same(#heard("news"), 1)
    Db.transaction(function() Db.transaction(function() Live.publish("news", {}) end, "other") end)
    T.same(#heard("news"), 2)
  end)
end)

T.test("live events: a transaction the app begins on the driver itself", function()
  for _, kept in ipairs({ "default", "other" }) do
    with_two(kept, function()
      local driver = Db.connection()
      driver:exec("BEGIN")
      write()
      T.same(#heard(), 0)
      driver:exec("COMMIT")
      T.same(#heard(), 1)
      driver:exec("BEGIN IMMEDIATE")
      write()
      driver:exec("ROLLBACK")
      T.same(#heard(), 1)
      Db.execute("BEGIN")
      write()
      Db.execute("INSERT INTO notes (n) VALUES (7); COMMIT") -- (the word need not come first)
      T.same(#heard(), 2)
      Db.execute("BEGIN")
      write()
      driver:exec("ROLLBACK; BEGIN; INSERT INTO notes (n) VALUES (8); COMMIT")
      T.same(#heard(), 2)
    end)
  end
end)

T.test("live events: the numbers go on in a new database, and none is left out", function()
  local dir = fs.mkdtemp("lyn-live")
  local function fresh(name)
    Lyn.reset_all()
    if name then Db.connect("sqlite:" .. dir .. "/" .. name) else Live.use_redis({}) end
  end
  for _, name in ipairs({ "one", "two", false }) do -- (without a database the transport keeps the events)
    fresh(name)
    local cursor
    for i = 1, 5 do
      local id = Live.publish("news", { i = i }).id
      T.ok(cursor == nil or id > cursor, "each number is higher")
      cursor = id
    end
    local clock = math.floor(fs.hrtime_ms())
    T.ok(cursor >= clock - 5000, "from the clock")
    -- (without a database they go on from this process's last one, which a test with a clock of its own may have set ahead)
    if name then T.ok(cursor <= clock + 5, "no further than the clock") end
    T.same(#heard("news"), 5)
    fs.sleep_ms(10)
    fresh(name and name .. "-new")
    Live.publish("news", { i = 6 })
    local got = Live.since({ "news" }, cursor, 10)
    T.same({ #got.events, got.events[1] and got.events[1].payload.i, got.cursor > cursor }, { 1, 6, true })
  end
  -- A clock that is behind the last number (it was set back)
  fresh("back")
  Live.ensure_table()
  local ahead = math.floor(fs.hrtime_ms()) + 1e9
  Db.execute("INSERT INTO _lyn_live_events (id, channel, created_at) VALUES (?, 'news', 0)", { ahead })
  T.same(Live.publish("news", {}).id, ahead + 1)
  Lyn.reset_all()
end)

T.test("live events: pruning counts events, whatever their numbers", function()
  Lyn.reset_all()
  Db.connect("sqlite::memory:")
  for i = 1, 6 do
    Live.publish("news", { i = i })
    fs.sleep_ms(3)
  end
  T.same(Live.prune_to(4), 2)
  T.same({ #heard("news"), heard("news")[1].payload.i }, { 4, 3 })
  T.same(Live.prune_to(4), 0)
  T.same(Live.prune_to(0), 4)
  Lyn.reset_all()
end)

T.test("live events and jobs: tables first made in a transaction that is undone aren't taken for made", function()
  local function first(work, again)
    Lyn.reset_all()
    Db.connect("sqlite::memory:")
    undone(nil, work)
    again()
    Lyn.reset_all()
    Db.connect("sqlite::memory:")
    Db.execute("BEGIN")
    work()
    Db.execute("ROLLBACK")
    again()
  end
  first(function() Queue.dispatch("mail", {}) end, function()
    Queue.dispatch("mail", {})
    T.same(Queue.stats().pending or Queue.stats().queued or #Db.select("SELECT * FROM _lyn_jobs"), 1)
  end)
  first(function() Live.ensure_table() end, function()
    Live.publish("news", { n = 1 })
    T.same(#heard("news"), 1)
  end)
  first(function() Lyn.Permissions.save_role({ slug = "x", name = "X", permissions = {} }) end, function()
    Lyn.Permissions.save_role({ slug = "x", name = "X", permissions = {} })
    T.same(#Lyn.Permissions.list_roles(), 1)
  end)
  Lyn.reset_all()
end)

local PAGES = {
  ["ui/pages/index.lynl"] = [[
function load_rows()
  local rows = Db.select("SELECT n FROM notes")
  if on_read then on_read() end
  return rows
end

function Index()
  local first = load_rows()
  return <div><Named /><Tracked /><Passed rows={first} /></div>
end

function Named()
  local rows = live("news", load_rows())
  return <p>{#rows}</p>
end

function Tracked()
  local rows = live(db("notes"):get())
  return <p>{#rows}</p>
end

function Passed(rows)
  local shown = live("news", rows)
  return <p>{#shown}</p>
end
]],
  ["ui/pages/around.lynl"] = [[
function Around()
  local rows = load_rows()
  local shown = live("news", rows)
  return <p>{#shown}</p>
end
]],
  ["ui/pages/plain.lynl"] = "function Plain()\n  return <p>plain</p>\nend\n",
}

T.test("live values: a change that comes while the page reads them is heard of", function()
  S.with_project(PAGES, function(_, project)
    Db.connect("sqlite::memory:")
    Db.execute("CREATE TABLE notes (n INTEGER)")
    Live.channel("news", true)
    Live.watch("notes")
    local app = Lyn.App.new(project)
    local t = AppTester.new(app)
    local before = Live.publish("news", { n = 0 }).id
    local wrote
    rawset(_G, "on_read", function()
      if wrote then return end
      Db.execute("INSERT INTO notes VALUES (1)")
      wrote = Live.publish("news", { n = 1 }).id
    end)
    local ok, err = pcall(function()
      local html = t:get("/around"):assert_ok().body
      T.contains(html, "cursor")
      local cursor = tonumber(html:match('cursor&quot;:(%d+)') or html:match('"cursor":(%d+)'))
      T.same(cursor, before, "the number from before the value")
      T.same(#Live.since({ "news" }, cursor, 10).events, 1)
      -- One number for the whole page
      wrote = nil
      local n, latest = 0, Live.latest_cursor
      Live.latest_cursor = function(...) n = n + 1 return latest(...) end
      html = t:get("/"):assert_ok().body
      T.same(n, 1)
      local seen = {}
      for c in html:gsub("&quot;", '"'):gmatch('"cursor":(%d+)') do seen[c] = true end
      local count = 0
      for _ in pairs(seen) do count = count + 1 end
      T.same(count, 1)
      -- ... that a page without live values doesn't ask for
      n = 0
      t:get("/plain"):assert_ok()
      T.same(n, 0)
      -- A page is shown even when the events can't be read
      Live.latest_cursor = function() error("no events", 0) end
      local told
      Lyn.ServerRegistry.configure({ error_reporter = function(e, where) told = where .. ": " .. tostring(e) end })
      html = t:get("/around"):assert_ok().body:gsub("&quot;", '"')
      T.contains(html, '"cursor":0')
      T.same(told, "live events: no events")
      Live.latest_cursor = latest
    end)
    rawset(_G, "on_read", nil)
    if not ok then error(err, 0) end
  end)
end)

T.test("live/send tells what the transport answered", function()
  S.with_app({}, function(t)
    local answer = function() return nil, "connection refused" end
    Live.use_redis({ executor = function(...) return answer(...) end })
    local got = S.studio(t, "live/send", { channel = "news", payload = "{}" })
    T.same(got.status, 500)
    T.contains(got:json().error, "connection refused")
    answer = function() return 0 end -- (nobody listens: that isn't an error)
    S.studio(t, "live/send", { channel = "news", payload = "{}" }):assert_ok()
    T.ok(Live.publish("news", {}).id)
  end)
end)
