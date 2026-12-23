-- lyn.cache: the four stores, remember(), expiry, and what happens when Redis is slow, gone or refuses us.
local T = require("harness")
local Lyn = require("lyn")
local Cache = require("lyn.cache")
local NodeServer = require("node_server")
local AppTester = require("lyn.testing.app_tester")
local fs = require("lyn.util.fs")

local function quiet(fn)
  local errors = {}
  Lyn.ServerRegistry.configure({ error_reporter = function(e) errors[#errors + 1] = tostring(e) end })
  local ok, err = pcall(fn, errors)
  Lyn.ServerRegistry.reset()
  if not ok then error(err, 0) end
end

-- What every store must do
local function contract(name)
  T.eq(Cache.get("missing"), nil, name)
  T.eq(Cache.get("missing", 5), 5, name)
  T.ok(Cache.put("user:1", { name = "Zoë", tags = { "a", "b" }, admin = false }, 60), name)
  local u = Cache.get("user:1")
  T.eq(u.name, "Zoë", name)
  T.eq(u.tags[2], "b", name)
  u.name = "changed" -- a copy: the cache keeps what was put
  T.eq(Cache.get("user:1").name, "Zoë", name)
  T.ok(Cache.put("flag", false), name)
  T.eq(Cache.get("flag", "default"), false, name)
  T.ok(Cache.has("flag") and not Cache.has("nope"), name)
  T.ok(Cache.forget("flag"), name)
  T.ok(Cache.forget("flag"), name .. ": forgetting twice")
  T.ok(not Cache.has("flag"), name)

  local runs = 0
  local function slow() runs = runs + 1; return { n = runs } end
  T.eq(Cache.remember("stats", 60, slow).n, 1, name)
  T.eq(Cache.remember("stats", 60, slow).n, 1, name)
  T.eq(runs, 1, name)
  T.err(function() Cache.remember("boom", 60, function() error("no rates today") end) end, "no rates today")
  T.ok(not Cache.has("boom"), name)
  T.eq(Cache.remember("none", 60, function() return nil end), nil, name)
  T.ok(not Cache.has("none"), name)

  -- time: short and then gone; 0 is gone at once
  Cache.put("short", 1, 0.03)
  T.eq(Cache.get("short"), 1, name)
  local until_ms = fs.hrtime_ms() + 2000
  while Cache.has("short") and fs.hrtime_ms() < until_ms do fs.sleep_ms(5) end
  T.ok(not Cache.has("short"), name .. ": expired")
  Cache.put("user:1", 1, 0)
  T.ok(not Cache.has("user:1"), name)

  Cache.put("a/../../b", 1, 60)
  Cache.put("*", 2, 60)
  T.eq(Cache.get("a/../../b"), 1, name)

  -- What Studio lists: keys, sizes and times, never values, the first by name and no more than asked for (Redis has no order: any of them)
  Cache.put("é +%20\"\n", "value-of-it")
  Cache.put("gone", 1, 0)
  local seen = Cache.inspect(200)
  T.ok(seen.listed and not seen.error, name .. ": " .. tostring(seen.error))
  local keys, by = {}, {}
  for i, e in ipairs(seen.entries) do keys[i], by[e.key] = e.key, e end
  T.same(keys, { "*", "a/../../b", "stats", "é +%20\"\n" }, name)
  T.same({ by["é +%20\"\n"].expiresAt, by["é +%20\"\n"].bytes }, { nil, #'"value-of-it"' }, name)
  T.ok(math.abs(by.stats.expiresAt - os.time() - 60) <= 2, name .. ": " .. tostring(by.stats.expiresAt))
  T.same(#Cache.inspect(2).entries, 2, name)
  T.ok(Cache.flush(), name)
  T.ok(not Cache.has("a/../../b") and not Cache.has("*") and not Cache.has("stats"), name .. ": flushed")
end

T.test("Cache: the memory store, its size limit, and wrong arguments", function()
  Cache.reset()
  contract("memory")
  Cache.use_memory({ max_entries = 20 })
  for i = 1, 20 do Cache.put("k" .. i, i, 60) end
  Cache.put("k21", 21, 60)
  T.ok(Cache.has("k21") and Cache.has("k20") and not Cache.has("k1"), "the oldest make room")
  T.ok(Cache.store().size <= 20)
  T.err(function() Cache.get("") end, "non-empty string")
  T.err(function() Cache.put("x", nil) end, "nothing to keep")
  T.err(function() Cache.put("x", 1, "60") end, "number of seconds")
  T.err(function() Cache.put("x", "\255\254", 60) end, "can't be read back")
  T.err(function() Cache.remember("x", 60, function() return "\255" end) end, "can't be read back")
  T.err(function() Cache.remember("x", 60) end, "needs a function")
  Cache.reset()
end)

T.test("Cache: the file store is private, shared by processes, and cleans up", function()
  local dir = fs.join(fs.realpath(fs.mkdtemp("lyn-cache")), "app")
  Cache.use_file(dir)
  contract("file")
  Cache.put("from-here", { 1, 2 }, 60)
  local bit = require("bit")
  local files = fs.list_dir(dir)
  T.eq(#files, 1)
  T.eq(bit.band(fs.stat(dir).mode, 0x1FF), 0x1C0)
  T.eq(bit.band(fs.stat(fs.join(dir, files[1])).mode, 0x1FF), 0x180)
  local p = io.popen("luajit -e 'package.path=\"" .. T.root .. "/lua/?.lua;\" .. package.path; local C = require(\"lyn.cache\"); "
    .. "C.use_file(\"" .. dir .. "\"); io.write(C.get(\"from-here\")[2])'")
  T.eq(p:read("*a"), "2")
  p:close()
  -- flush leaves files that aren't the cache's
  fs.write_file(fs.join(dir, "notes.txt"), "mine")
  Cache.put("old", 1, 0.001)
  fs.sleep_ms(5)
  T.eq(Cache.store():prune(), 1)
  T.ok(Cache.flush())
  T.eq(fs.list_dir(dir)[1], "notes.txt")
  Cache.reset()
  fs.rm_rf(fs.dirname(dir))
end)

T.test("Cache: the Redis store over a socket: password, database, long values, a dropped connection, flush by prefix", function()
  quiet(function(errors)
    local redis = NodeServer.start("fake-redis.cjs", { "hunter2secret" })
    local ok, err = pcall(function()
      Cache.use_redis({ port = redis.port, password = "hunter2secret", db = 3, timeout_ms = 15000 })
      contract("redis")
      T.contains(redis.log(), "SELECT 3")
      local big = string.rep("x", 300000)
      Cache.put("big", big, 60)
      T.ok(Cache.get("big") == big, "a value in many pieces")
      T.eq(Cache.get("drop"), "back", errors[1]) -- the server hung up; asked again on a new connection
      T.eq(#errors, 0, errors[1])

      -- another prefix in the same Redis is not ours to flush
      Cache.use_redis({ port = redis.port, password = "hunter2secret", timeout_ms = 15000, prefix = "shop*:" })
      for i = 1, 5 do Cache.put("k" .. i, i) end
      Cache.use_redis({ port = redis.port, password = "hunter2secret", timeout_ms = 15000, prefix = "shop-b:" })
      Cache.put("theirs", 1)
      Cache.use_redis({ port = redis.port, password = "hunter2secret", timeout_ms = 15000, prefix = "shop*:" })
      T.ok(Cache.flush())
      T.ok(not Cache.has("k1") and not Cache.has("k5"))
      Cache.use_redis({ port = redis.port, password = "hunter2secret", timeout_ms = 15000, prefix = "shop-b:" })
      T.eq(Cache.get("theirs"), 1)
      Cache.use_redis({ port = redis.port, password = "hunter2secret", timeout_ms = 15000, prefix = "" })
      T.err(function() Cache.flush() end, "prefix")

      -- a Redis that hangs costs one timeout, then nobody waits for a while
      Cache.use_redis({ port = redis.port, password = "hunter2secret", timeout_ms = 100 })
      local t0 = fs.hrtime_ms()
      T.eq(Cache.get("slow", "default"), "default")
      for _ = 1, 20 do T.eq(Cache.remember("anything", 60, function() return "computed" end), "computed") end
      T.ok(fs.hrtime_ms() - t0 < 1000, "waited " .. (fs.hrtime_ms() - t0) .. " ms")
      T.eq(#errors, 1)

      -- a wrong password is reported without repeating it
      Cache.use_redis({ port = redis.port, password = "wrongsecret" })
      T.eq(Cache.get("x"), nil)
      T.eq(Cache.forget("x"), false)
      T.contains(errors[2], "refused the username or password")
      T.ok(not table.concat(errors):find("secret", 1, true))
      Cache.use_redis({ port = redis.port, password = "wrongsecret" })
      local seen = Cache.inspect()
      T.eq(#seen.entries, 0)
      T.contains(seen.error, "refused the username or password")
      T.ok(not seen.error:find("secret", 1, true), seen.error)
    end)
    redis.stop()
    Cache.reset()
    if not ok then error(err, 0) end
  end)
end)

T.test("Cache: an OpenResty shared dictionary, and Cache in a .lynl file", function()
  local before = rawget(_G, "ngx")
  local kept = {}
  rawset(_G, "ngx", { shared = { app = {
    get = function(_, k) local e = kept[k]; if e and (e[2] == 0 or e[2] > fs.hrtime_ms()) then return e[1] end end,
    set = function(_, k, v, ttl) kept[k] = { v, ttl == 0 and 0 or fs.hrtime_ms() + ttl * 1000 }; return true end,
    delete = function(_, k) kept[k] = nil end,
    get_keys = function(_, max) local out = {}; for k in pairs(kept) do if #out < max or max == 2 then out[#out + 1] = k end end return out end,
    ttl = function(_, k) return kept[k][2] == 0 and 0 or (kept[k][2] - fs.hrtime_ms()) / 1000 end,
    flush_all = function() kept = {} end,
  } } })
  local ok, err = pcall(function()
    Cache.use_shared("app")
    contract("ngx.shared")
    T.err(function() Cache.use_shared("other") end, "lua_shared_dict other")
  end)
  rawset(_G, "ngx", before)
  Cache.reset()
  if not ok then error(err, 0) end

  Lyn.reset_all()
  local dir = fs.realpath(fs.mkdtemp("lyn-cache-app"))
  fs.write_file(fs.join(dir, "lyn.json"), "{}")
  fs.write_file(fs.join(dir, "ui/pages/index.lynl"), [[
local runs = 0
function Rates()
  local rates = Cache.remember("fx", 300, function() runs = runs + 1; return { eur = runs } end)
  return <p>{rates.eur}</p>
end
]])
  local t = AppTester.new(Lyn.App.new(Lyn.Project.from_config(fs.join(dir, "lyn.json"))))
  t:get("/"):assert_ok():assert_see("<p>1</p>")
  t:get("/"):assert_ok():assert_see("<p>1</p>")
  fs.rm_rf(dir)
end)

-- CI starts one (LYN_TEST_REDIS=host:port in the coverage job); a stand-in answers what we think a Redis answers.
T.test("a real Redis: what every store must do, only our own keys are flushed, and live events are published", function()
  local address = os.getenv("LYN_TEST_REDIS")
  if not address or address == "" then return end
  quiet(function(errors)
    local host, port = address:match("^(.*):(%d+)$")
    local prefix = "lyn-test-" .. fs.getpid() .. "-" .. fs.hrtime_ms() .. "*:" -- (the star is one, not a pattern)
    local function with(p) Cache.use_redis({ host = host, port = tonumber(port), timeout_ms = 5000, prefix = p }) end
    with(prefix .. "b:")
    Cache.put("theirs", 1, 60)
    with((prefix:gsub("%*", "x")) .. "a:")
    Cache.put("theirs", 1, 60)
    with(prefix .. "a:")
    contract("a real Redis")
    local big = ("x"):rep(300000)
    Cache.put("big", big, 60)
    T.ok(Cache.get("big") == big, "a value in many pieces")
    T.ok(Cache.flush())
    T.ok(not Cache.has("big"))
    for _, p in ipairs({ prefix .. "b:", (prefix:gsub("%*", "x")) .. "a:" }) do
      with(p)
      T.eq(Cache.get("theirs"), 1, p)
      T.ok(Cache.flush())
    end
    T.eq(#errors, 0, errors[1])

    local client = require("lyn.util.redis_client").new({ host = host, port = tonumber(port), timeout_ms = 5000 })
    local replies = {}
    local transport = require("lyn.live.redis_transport").new({ prefix = prefix, executor = function(...)
      local reply, why = client:command(...)
      replies[#replies + 1] = reply
      return reply, why
    end })
    T.eq(transport:publish("orders", { payload = { n = 1 } }).payload.n, 1)
    T.eq(tonumber(replies[1]), 0, "nobody listens")
    transport.executor = function() return client:command("PUBLISH", "too few") end
    local event, why = transport:publish("orders", { payload = 1 })
    T.eq(event, nil)
    T.contains(why, "wrong number of arguments")
  end)
end)
