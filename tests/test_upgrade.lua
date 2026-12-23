-- What an app kept under Lyn Lua 0.8.1 (its database, its sessions, its cache) is opened by this version: nothing in it is
-- lost, and it goes on. The other tests all begin with new ones, so they can't see what only an older version wrote.
local T = require("harness")
local S = require("support")
local AppTester = require("lyn.testing.app_tester")
local Lyn = require("lyn")
local Migrator = require("lyn.db.migrator")
local Schema = require("lyn.db.schema")
local fs = require("lyn.util.fs")
local Db, Live, Permissions, Queue = Lyn.Db, Lyn.Live, Lyn.Permissions, Lyn.Queue

local SQL = [[
CREATE TABLE lyn_permission_objects (key TEXT PRIMARY KEY, label TEXT NOT NULL DEFAULT '', group_name TEXT NOT NULL DEFAULT 'General',
  description TEXT NOT NULL DEFAULT '', source TEXT NOT NULL DEFAULT 'code', created_at TEXT NOT NULL DEFAULT CURRENT_TIMESTAMP);
CREATE TABLE lyn_roles (id INTEGER PRIMARY KEY AUTOINCREMENT, slug TEXT NOT NULL UNIQUE, name TEXT NOT NULL, description TEXT NOT NULL DEFAULT '',
  created_at TEXT NOT NULL DEFAULT CURRENT_TIMESTAMP);
CREATE TABLE lyn_role_permissions (role_id INTEGER NOT NULL, permission_key TEXT NOT NULL, PRIMARY KEY (role_id, permission_key));
CREATE TABLE lyn_user_groups (id INTEGER PRIMARY KEY AUTOINCREMENT, slug TEXT NOT NULL UNIQUE, name TEXT NOT NULL,
  description TEXT NOT NULL DEFAULT '', created_at TEXT NOT NULL DEFAULT CURRENT_TIMESTAMP);
CREATE TABLE lyn_user_group_members (group_id INTEGER NOT NULL, user_id TEXT NOT NULL, PRIMARY KEY (group_id, user_id));
CREATE TABLE lyn_group_roles (group_id INTEGER NOT NULL, role_id INTEGER NOT NULL, PRIMARY KEY (group_id, role_id));
CREATE TABLE lyn_user_roles (user_id TEXT NOT NULL, role_id INTEGER NOT NULL, PRIMARY KEY (user_id, role_id));
CREATE TABLE "_lyn_migrations" ("id" INTEGER PRIMARY KEY AUTOINCREMENT, "migration" TEXT NOT NULL UNIQUE, "batch" INTEGER NOT NULL,
  "ran_at" TEXT NOT NULL DEFAULT CURRENT_TIMESTAMP);
CREATE TABLE "users" ("id" INTEGER PRIMARY KEY AUTOINCREMENT, "name" TEXT NOT NULL, "email" TEXT NOT NULL UNIQUE, "password" TEXT NOT NULL,
  "role" TEXT NOT NULL);
CREATE TABLE _lyn_jobs (id INTEGER PRIMARY KEY AUTOINCREMENT, queue TEXT NOT NULL DEFAULT 'default', name TEXT NOT NULL,
  payload TEXT NOT NULL DEFAULT '{}', priority INTEGER NOT NULL DEFAULT 0, attempts INTEGER NOT NULL DEFAULT 0,
  max_attempts INTEGER NOT NULL DEFAULT 3, available_at INTEGER NOT NULL, reserved_at INTEGER, reserved_until INTEGER, unique_key TEXT,
  created_at INTEGER NOT NULL);
CREATE INDEX idx_lyn_jobs_ready ON _lyn_jobs (queue, reserved_until, priority, available_at, id);
CREATE TABLE _lyn_job_unique_keys (unique_key TEXT PRIMARY KEY, job_id INTEGER NOT NULL, created_at INTEGER NOT NULL);
CREATE TABLE _lyn_failed_jobs (id INTEGER PRIMARY KEY AUTOINCREMENT, queue TEXT NOT NULL, name TEXT NOT NULL, payload TEXT NOT NULL,
  error TEXT NOT NULL, attempts INTEGER NOT NULL, failed_at INTEGER NOT NULL, owner_id TEXT, unique_key TEXT, priority INTEGER NOT NULL DEFAULT 0,
  max_attempts INTEGER NOT NULL DEFAULT 3);
CREATE TABLE _lyn_job_progress (job_id INTEGER PRIMARY KEY, name TEXT NOT NULL, queue TEXT NOT NULL DEFAULT 'default',
  status TEXT NOT NULL DEFAULT 'queued', progress INTEGER NOT NULL DEFAULT 0, message TEXT NOT NULL DEFAULT '', result TEXT, error TEXT,
  owner_id TEXT, updated_at INTEGER NOT NULL);
CREATE TABLE _lyn_live_events (id INTEGER PRIMARY KEY AUTOINCREMENT, channel TEXT NOT NULL, payload TEXT NOT NULL DEFAULT '{}',
  created_at INTEGER NOT NULL);
CREATE INDEX idx_lyn_live_ch_id ON _lyn_live_events (channel, id);
INSERT INTO lyn_permission_objects VALUES ('reports.view', 'View reports', 'Reports', '', 'code', '2026-12-23 16:28:28');
INSERT INTO lyn_roles VALUES (1, 'editor', 'Editor', 'writes', '2026-12-23 16:28:29'), (2, 'manager', 'Manager', '', '2026-12-23 16:28:29');
INSERT INTO lyn_role_permissions VALUES (1, 'reports.view'), (1, 'Pages.Edit'), (2, 'refunds.*');
INSERT INTO lyn_user_groups VALUES (1, 'helpers', 'Helpers', '', '2026-12-23 16:28:29');
INSERT INTO lyn_user_group_members VALUES (1, '3');
INSERT INTO lyn_group_roles VALUES (1, 2);
INSERT INTO lyn_user_roles VALUES ('5', 2), ('2', 1);
INSERT INTO _lyn_migrations VALUES (1, '2026_01_01_000001_users.lua', 1, '2026-12-23 16:28:28'), (2, '2026_01_02_000001_notes.lua', 1,
  '2026-12-23 16:28:28');
INSERT INTO users VALUES (1, 'Ann', 'ann@x.example', 'x', 'admin'), (2, 'Ed', 'ed@x.example', 'x', 'editor'), (3, 'Greta', 'greta@x.example', 'x',
  'member'), (4, 'Sue', 'sue@x.example', 'x', 'support'), (5, 'Una', 'una@x.example', 'x', 'member');
INSERT INTO _lyn_jobs VALUES (2, 'default', 'note', '{"text":"waiting é"}', 0, 0, 3, {now}, NULL, NULL, NULL, {now}), (3, 'default', 'note',
  '{"text":"delayed"}', 0, 0, 3, 4102444800, NULL, NULL, NULL, {now}), (4, 'default', 'note', '{"text":"unique"}', 0, 0, 3, {now}, NULL, NULL, 'u1',
  {now}), (5, 'mails', 'note', '{"text":"mails"}', 0, 0, 3, {now}, NULL, NULL, NULL, {now});
INSERT INTO _lyn_job_unique_keys VALUES ('u1', 4, {now});
INSERT INTO _lyn_failed_jobs VALUES (1, 'default', 'boom', '{"x":1}', 'bootstrap.lua:24: no luck', 1,
  {now}, NULL, NULL, 0, 1);
INSERT INTO _lyn_job_progress VALUES (1, 'boom', 'default', 'failed', 0, 'bootstrap.lua:24: no luck',
  NULL, 'bootstrap.lua:24: no luck', NULL, {now}), (2, 'note', 'default', 'queued', 0, 'Queued', NULL,
  NULL, NULL, {now}), (3, 'note', 'default', 'queued', 0, 'Queued', NULL, NULL, NULL, {now}), (4, 'note', 'default', 'queued', 0, 'Queued', NULL,
  NULL, NULL, {now}), (5, 'note', 'mails', 'queued', 0, 'Queued', NULL, NULL, NULL, {now});
INSERT INTO _lyn_live_events VALUES (2, 'news', '{"n":0}', {now}), (3, 'news', '{"n":1}', {now}), (4, 'news', '{"n":2}', {now}), (5, 'news',
  '{"n":3}', {now}), (6, 'news', '{"n":4}', {now});
]]

local KEY = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"
local COOKIE = "a73d37c886d1f889396f044531146ef37f294819641e2b8f.ro0xEh_Mta6TwmsiZpfZzdfoDJ30Bco-jhPPKf_Tumc"
local FILES = {
  ["ui/pages/index.lynl"] = '-- @route("/")\nfunction HomePage()\n  local me = Auth.user()\n  return (<h1>Hello {me and me.name or "guest"}</h1>)\nend\n',
  ["storage/sessions/" .. COOKIE:match("^[^.]+") .. ".json"] = '{"data":{"_auth_id":2,"_csrf":"613f58e4884a837f","_flash_next":[],"_flash_now":[]},"expires":4102444800}',
  ["storage/cache/79f076abdd19a752db7267bfff2f9022161d120dea919fdaca2ffdfc24ca8c96.cache"] = '4102444800000\n{"a":1,"b":"é"}',
}

-- As a start of the server does. Returns a tester of the app, which has Studio on.
local function start(dir)
  Lyn.reset_all()
  Db.connect("sqlite:" .. fs.join(dir, "app.sqlite"), { wal = true })
  Lyn.Session.configure({ directory = fs.join(dir, "storage", "sessions") })
  local app = Lyn.App.new(Lyn.Project.new(dir))
  app:hot()
  return AppTester.new(app)
end

-- fn(tester, folder, the time the old version stopped at)
local function with_old(fn)
  S.with_env({ APP_KEY = KEY }, function()
    S.with_project(FILES, function(dir)
      local now = os.time()
      start(dir)
      for statement in (SQL:gsub("{now}", tostring(now)) .. "\n"):gmatch("(.-);\n") do Db.execute(statement) end
      fn(start(dir), dir, now)
    end)
  end)
end

T.test("upgrade: people keep their rights and stay signed in, at every start", function()
  with_old(function(_, dir)
    for nth = 1, 2 do -- (a start may leave something behind that the next one can't take)
      local t = start(dir)
      local may = {}
      for i, u in ipairs(Db.table("users"):order_by("id", "asc"):get()) do may[i] = u.name .. ": " .. table.concat(Permissions.effective_permissions(u), " ") end
      -- By a role of their own, the group, and nothing at all
      T.same(may, { "Ann: ", "Ed: Pages.Edit reports.view", "Greta: refunds.*", "Sue: ", "Una: refunds.*" }, "start " .. nth)
      local group = Permissions.list_groups()[1]
      T.same({ group.slug, group.role_ids, group.member_ids }, { "helpers", { 2 }, { "3" } })
      t.cookies.lyn_session = COOKIE
      T.contains(t:get("/").body, "Hello Ed")
      Permissions.ensure_tables() -- (as the first change to a role does)
    end
    Lyn.Cache.use_file(fs.join(dir, "storage", "cache"))
    T.same(Lyn.Cache.get("kept"), { a = 1, b = "é" }, "an entry of the cache")
  end)
end)

T.test("upgrade: waiting jobs run once, the failed one can run again, the delayed one waits", function()
  with_old(function(t, _, now)
    -- Studio is the first that reads them: _lyn_failed_jobs has no error_type yet
    local shown = S.studio(t, "queue"):assert_ok():json()
    T.same({ shown.stats.pending, shown.stats.delayed, shown.stats.failed }, { 3, 1, 1 })
    T.same({ shown.failed[1].error_message, shown.failed[1].failed_at }, { "bootstrap.lua:24: no luck", now })

    local ran = {}
    Queue.register("note", function(p) ran[#ran + 1] = p.text end)
    Queue.register("boom", function() error("still no luck", 0) end)
    T.same(Queue.dispatch("note", { text = "again" }, { unique_key = "u1" }), 4, "the key is still taken")
    Queue.work_all()
    table.sort(ran)
    T.same(ran, { "mails", "unique", "waiting é" })
    T.same(#Queue.work_all(), 0, "once")
    T.same(Queue.retry_all(), 1)
    Queue.work_all()
    T.same({ Queue.failed(5)[1].error, Queue.failed(5)[1].error_type }, { "still no luck", "error" }, "the table takes what this version adds")
    Queue.register("boom", function() ran[#ran + 1] = "boom" end)
    Queue.retry_all()
    Queue.work_all()
    T.same(ran[4], "boom")
    local stats = Queue.stats()
    T.same({ stats.pending, stats.delayed, stats.failed }, { 0, 1, 0 })
  end)
end)

T.test("upgrade: live events go on with higher numbers", function()
  with_old(function()
    Live.channel("news", function() return true end)
    T.same(Live.latest_cursor({ "news" }), 6)
    local id = Live.publish("news", { n = "new" }).id
    T.ok(id > 6, "a higher number")
    local events = Live.since({ "news" }, 6, 100).events
    T.same({ #events, events[1].id, events[1].payload.n }, { 1, id, "new" }, "a page that was open gets it")
  end)
end)

T.test("upgrade: only the migration that waited runs, and it can be undone alone", function()
  with_old(function(_, dir)
    for _, name in ipairs({ "2026_01_01_000001_users", "2026_01_02_000001_notes", "2026_12_24_000002_more" }) do
      fs.write_file(fs.join(dir, "database", "migrations", name .. ".lua"), 'local Db = require("lyn.db.db")\n'
        .. 'return { up = function() Db.execute("CREATE TABLE made (id INTEGER)") end, down = function() Db.execute("DROP TABLE made") end }')
    end
    local all = Migrator.new(fs.join(dir, "database", "migrations"))
    T.same(all:migrate(), { "2026_12_24_000002_more.lua" })
    T.same(all:migrate(), {})
    T.same(all:rollback(), { "2026_12_24_000002_more.lua" })
    T.ok(not Schema.has_table("made"))
  end)
end)
