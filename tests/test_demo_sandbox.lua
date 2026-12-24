-- What the operating system refuses the process of a demo from GitHub (lyn.dev.demo_sandbox), asked for directly, without
-- the limits that Lua itself puts on a demo's code: those have tests in test_studio_remote.lua.
local T = require("harness")
local S = require("support")
local ffi = require("ffi")
local bit = require("bit")
local Process = require("lyn.util.process")
local RemoteDemo = require("lyn.dev.remote_demo")
local Sandbox = require("lyn.dev.demo_sandbox")
local fs = require("lyn.util.fs")

-- What the kernel would answer to a call: its rules for struct sock_filter, as far as the filter uses them
local function answer(program, machine, call)
  local at, value = 1, nil
  while true do
    local op = program[at] or error("the filter ends without an answer")
    local code, yes, no, k = op[1], op[2], op[3], op[4]
    if code == 0x20 then value = k == 4 and machine or call
    elseif code == 0x15 then at = at + (value == k and yes or no)
    elseif code == 0x35 then at = at + (value >= k and yes or no)
    elseif code == 0x06 then return ({ [0x7FFF0000] = "allowed", [0x80000000] = "killed", [0x00050001] = "refused" })[k]
    else error("unknown operation " .. code) end
    at = at + 1
  end
end

local REFUSED = {
  x64 = { open = 2, openat = 257, openat2 = 437, creat = 85, socket = 41, connect = 42, sendto = 44, sendmsg = 46, bind = 49,
    execve = 59, execveat = 322, fork = 57, vfork = 58, clone = 56, clone3 = 435, unlink = 87, unlinkat = 263, rename = 82,
    renameat2 = 316, mkdir = 83, link = 86, symlink = 88, truncate = 76, ftruncate = 77, chmod = 90, fchmod = 91, chdir = 80,
    kill = 62, tgkill = 234, tkill = 200, ptrace = 101, process_vm_readv = 310, io_uring_setup = 425, ioctl = 16, dup2 = 33,
    sendfile = 40, memfd_create = 319, prctl = 157, seccomp = 317, stat = 4, readlink = 89, getdents64 = 217, mount = 165,
    setrlimit = 160, prlimit64 = 302, bpf = 321, userfaultfd = 323, shmget = 29, unknown = 9999 },
  arm64 = { openat = 56, openat2 = 437, socket = 198, connect = 203, sendto = 206, sendmsg = 211, bind = 200, execve = 221,
    execveat = 281, clone = 220, clone3 = 435, unlinkat = 35, renameat = 38, renameat2 = 276, mkdirat = 34, linkat = 37,
    symlinkat = 36, truncate = 45, ftruncate = 46, fchmod = 52, chdir = 49, kill = 129, tgkill = 131, tkill = 130, ptrace = 117,
    process_vm_readv = 270, io_uring_setup = 425, ioctl = 29, dup3 = 24, sendfile = 71, memfd_create = 279, prctl = 167,
    seccomp = 277, readlinkat = 78, getdents64 = 61, mount = 40, setrlimit = 164, prlimit64 = 261, bpf = 280, unknown = 9999 },
}

T.test("demo sandbox: on Linux, only the calls a page needs go through", function()
  for arch, refused in pairs(REFUSED) do
    local column, machine = unpack(Sandbox.MACHINES[arch])
    local program = Sandbox.program(arch)
    T.ok(#program < 4096, "the kernel takes no more")
    local taken = {}
    for name, numbers in pairs(Sandbox.ALLOWED) do
      if numbers[column] then
        T.same(answer(program, machine, numbers[column]), "allowed", arch .. " " .. name)
        T.ok(not taken[numbers[column]], arch .. ": " .. name .. " has the number of " .. tostring(taken[numbers[column]]))
        taken[numbers[column]] = name
      end
    end
    for name, call in pairs(refused) do T.same(answer(program, machine, call), "refused", arch .. " " .. name) end
    -- Another processor's calls (32 bits) have other meanings under the same numbers
    for _, other in ipairs({ 0x40000003, 0x40000028, Sandbox.MACHINES[arch == "x64" and "arm64" or "x64"][2] }) do
      T.same(answer(program, other, Sandbox.ALLOWED.read[column]), "killed", arch)
    end
  end
  local x32 = Sandbox.program("x64")
  T.same(answer(x32, 0xC000003E, 0x40000000), "refused", "x32: read")
  T.same(answer(x32, 0xC000003E, 0x40000001), "refused", "x32: write")
end)

T.test("demo sandbox: which systems keep a demo in, and what Studio says on the others", function()
  T.same(Sandbox.kept_in_by("OSX", "arm64"), "sandbox")
  T.same(Sandbox.kept_in_by("OSX", "x64"), "sandbox")
  T.same(Sandbox.kept_in_by("Linux", "x64"), "filter")
  T.same(Sandbox.kept_in_by("Linux", "arm64"), "filter")
  for _, system in ipairs({ { "Linux", "x86" }, { "Linux", "ppc" }, { "BSD", "x64" }, { "Windows", "x64" }, { "Other", "arm64" } }) do
    T.same(Sandbox.kept_in_by(unpack(system)), nil, table.concat(system, " "))
  end

  local kept_in_by, spawn_apart, started = Sandbox.kept_in_by, Process.spawn_apart, 0
  Sandbox.kept_in_by = function() return nil end
  Process.spawn_apart = function() started = started + 1 end
  local said = T.err(function() RemoteDemo.render("function B()\n  return <b>b</b>\nend", "function Demo()\n  return <B />\nend", "T") end)
  Sandbox.kept_in_by, Process.spawn_apart = kept_in_by, spawn_apart
  T.contains(said, "Demos aren't run on this system")
  T.contains(said, "Code tab")
  T.same(started, 0)
end)

-- Runs Lua code in a process of its own; `inside` is what it can use besides
local function apart(code, limits, env)
  local dir = fs.mkdtemp("lyn-sandbox-test")
  local file = fs.join(dir, "run.lua")
  fs.write_file(file, "package.path = " .. ("%q"):format(package.path) .. "\n" .. code)
  local pid, pipes = Process.spawn_apart({ Process.luajit(), file, dir }, { pipes = true, env = env or { PATH = "/usr/bin:/bin" } })
  local said, over = Process.listen(pid, pipes, limits or { seconds = 20, bytes = 100000, memory = 1e9 })
  return said, over, dir
end

T.test("demo sandbox: once shut in, a process can't open, change, start or signal anything", function()
  local said, over, dir = apart([[
    local ffi = require("ffi")
    local fs = require("lyn.util.fs")
    ffi.cdef("int socket(int, int, int); int execv(const char *, char *const *); int rename(const char *, const char *);"
      .. "int unlink(const char *); int truncate(const char *, long long); int fork(void); int getppid(void); int kill(int, int);"
      .. "int symlink(const char *, const char *); int pipe(int *); long syscall(long, ...);")
    local C, dir = ffi.C, arg[1]
    local parent = C.getppid()
    local function put(name) local f = assert(io.open(dir .. "/" .. name, "w")) f:write("kept") f:close() end
    put("one") put("two")
    require("lyn.dev.demo_sandbox").shut_in()
    local out = {}
    local function try(name, fn) out[#out + 1] = name .. "=" .. tostring(fn()) end
    try("read", function() return io.open("/etc/hosts") end)
    try("read own", function() return io.open(dir .. "/one") end)
    try("empty", function() return io.open(dir .. "/one", "w") end)
    try("make", function() return io.open(dir .. "/new", "w") end)
    try("mkdir", function() return C.mkdir(dir .. "/folder", ffi.new("int", 448)) end)
    try("remove", function() return C.unlink(dir .. "/one") end)
    try("rename", function() return C.rename(dir .. "/two", dir .. "/three") end)
    try("truncate", function() return C.truncate(dir .. "/two", 0) end)
    try("link", function() return C.symlink("/etc/hosts", dir .. "/link") end)
    try("connect", function() return C.socket(2, 1, 0) end)
    try("local socket", function() return C.socket(1, 1, 0) end)
    try("program", function() return C.execv("/bin/echo", ffi.new("char *[1]")) end)
    try("fork", function() local pid = C.fork() if pid == 0 then os.exit(0) end return pid end)
    try("signal", function() return C.kill(parent, 0) end)
    -- And what a page needs goes on: memory, compiled loops, the clock
    local sum = 0
    for i = 1, 5e6 do sum = sum + i % 7 end
    try("sum", function() return sum end)
    try("text", function() return #(("x"):rep(2e7)) end)
    try("clock", function() return os.time() > 1e9 and os.clock() > 0 and #os.date() > 5 end)
    print(table.concat(out, "\n"))
  ]])
  T.same(over, nil)
  T.same(said.output, "read=nil\nread own=nil\nempty=nil\nmake=nil\nmkdir=-1\nremove=-1\nrename=-1\ntruncate=-1\nlink=-1\nconnect=-1\n"
    .. "local socket=-1\nprogram=-1\nfork=-1\nsignal=-1\nsum=15000000\ntext=20000000\nclock=true\n", said.errors)
  T.same({ fs.read_file(fs.join(dir, "one")), fs.read_file(fs.join(dir, "two")), fs.is_file(fs.join(dir, "new")) }, { "kept", "kept", false })
  fs.rm_rf(dir)
end)

T.test("demo sandbox: a system that doesn't do its part is noticed, and nothing runs", function()
  for what, stub in pairs({
    -- A second time: macOS refuses another sandbox, and Linux's filter another filter
    ["Demos aren't run here"] = "S.shut_in()",
    ["the system doesn't keep them in"] = "S.kept_in_by = function() return 'other' end",
    ["doesn't keep them in"] = "S.kept_in_by = function() return nil end",
  }) do
    local said, _, dir = apart("local S = require('lyn.dev.demo_sandbox')\n" .. stub .. "\nS.shut_in()\nprint('went on')")
    fs.rm_rf(dir)
    T.same(said.output, "", stub)
    T.contains(said.errors, what)
  end
  -- The process of a demo asks before the demo's code runs
  local spawn_apart = Process.spawn_apart
  function Process.spawn_apart(argv, opts)
    return spawn_apart({ argv[1], "-e", "local r = require\n"
      .. "function require(name)\n  local m = r(name)\n  if name == 'lyn.dev.demo_sandbox' then m.kept_in_by = function() return 'other' end end\n  return m\nend",
      unpack(argv, 2) }, opts)
  end
  local said = T.err(function() RemoteDemo.render("local ran = error('the code ran')\nfunction B()\n  return <b>b</b>\nend",
    "function Demo()\n  return <B />\nend", "T") end)
  Process.spawn_apart = spawn_apart
  T.same(said, "Demos aren't run here: the system doesn't keep them in")
end)

T.test("demo sandbox: limits on the process", function()
  local said, _, dir = apart("local S = require('lyn.dev.demo_sandbox')\nS.limit('file_size', 0)\nS.limit('core', 0)\n"
    .. "local f = io.open(arg[1] .. '/big', 'w')\nf:write('x')\nf:close()\nprint('went on')")
  T.ok(said.code ~= 0)
  T.same({ said.output, fs.read_file(fs.join(dir, "big")) or "" }, { "", "" })
  fs.rm_rf(dir)
  said, _, dir = apart("local S = require('lyn.dev.demo_sandbox')\nS.limit('cpu', 1)\nwhile true do end")
  T.ok(said.code ~= 0)
  fs.rm_rf(dir)
  said, _, dir = apart("local S = require('lyn.dev.demo_sandbox')\nS.limit('open_files', 1000000000000)\nprint('went on')")
  T.ok(said.code ~= 0 or said.output == "went on\n") -- (an administrator may raise it)
  fs.rm_rf(dir)
end)

T.test("a process apart: its output, errors and end; and the limits on time, output and memory", function()
  local function run(code, limits)
    local said, over, dir = apart(code, limits)
    fs.rm_rf(dir)
    return said, over
  end
  local said = run("io.stdout:write(('x'):rep(300000)) io.stderr:write('why') os.exit(3)", { seconds = 20, bytes = 300003 })
  T.same({ #said.output, said.errors, said.code }, { 300000, "why", 3 })
  T.same({ run("io.stdout:write(('x'):rep(300001))", { seconds = 20, bytes = 300000 }) }, { nil, "output" })
  T.same({ run("for i = 1, 1e9 do io.stderr:write(('x'):rep(1000)) end", { seconds = 20, bytes = 300000 }) }, { nil, "output" })
  local since = fs.hrtime_ms()
  T.same({ run("while true do end", { seconds = 0.5, bytes = 1000 }) }, { nil, "time" })
  -- One that closes its output, or leaves a child behind that holds it, isn't waited for longer
  T.same({ run("io.stdout:close() io.stderr:close() while true do end", { seconds = 0.5, bytes = 1000 }) }, { nil, "time" })
  T.ok(fs.hrtime_ms() - since < 10000)
  -- What a process that is stopped has started ends with it
  local marks = fs.mkdtemp("lyn-children")
  local _, why, dir = apart(("os.execute('(sleep 1; echo x > %s/late) & echo $! > %s/pid') while true do end"):format(marks, marks), { seconds = 0.4, bytes = 1000 })
  fs.rm_rf(dir)
  T.same({ why, fs.read_file(marks .. "/pid") ~= nil }, { "time", true })
  fs.sleep_ms(1300)
  T.same(fs.is_file(marks .. "/late"), false)
  fs.rm_rf(marks)
  T.contains(T.err(function() Process.spawn_apart({ "/no/such/program" }, { pipes = true }) end), "Could not start /no/such/program")
  -- (fast, and long before the time is over, also on a slow computer)
  T.same({ run("local all, ffi = {}, require('ffi') for i = 1, 64 do all[i] = ffi.new('char[?]', 16777216) ffi.fill(all[i], 16777216, 1) end "
    .. "while true do end", { seconds = 60, bytes = 1000, memory = 268435456 }) }, { nil, "memory" })
end)

T.test("a demo that takes all the memory is stopped, and says so", function()
  local said = T.err(function()
    RemoteDemo.render("function B()\n  return <b>b</b>\nend",
      "function Demo()\n  local all = {}\n  for i = 1, 1000 do all[i] = string.rep(i .. ' ', 1000000) end\n  return <p>{#all}</p>\nend",
      "T", { seconds = 60, max_memory = 200000000 })
  end)
  T.contains(said, "memory")
end)
