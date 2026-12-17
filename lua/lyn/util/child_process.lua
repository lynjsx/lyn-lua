-- Running child processes with an exit status, a timeout and a clear error for a missing binary (B3).
--
-- LuaJIT's io.popen():close() always returns true, so a failing or missing command looks like success. run() appends
-- the shell's $? to the output and parses it back; a missing or non-executable binary raises an error naming it;
-- every run has a deadline (coreutils `timeout`, else a perl alarm()).
local M = {}

local function shq(s)
  return "'" .. tostring(s):gsub("'", "'\\''") .. "'"
end
M.quote = shq

local which_cache = {}

-- Absolute path of an executable on PATH (or the path itself when it contains "/" and is executable), else nil.
function M.which(name)
  name = tostring(name or "")
  if name == "" then return nil end
  if which_cache[name] ~= nil then return which_cache[name] or nil end
  local found
  if name:find("/", 1, true) then
    found = os.execute("test -x " .. shq(name) .. " && test -f " .. shq(name))
    found = (found == 0 or found == true) and name or nil
  else
    local p = io.popen("command -v " .. shq(name) .. " 2>/dev/null")
    local out = p and p:read("*l") or nil
    if p then p:close() end
    found = (out and out ~= "") and out or nil
  end
  which_cache[name] = found or false
  return found
end

local timeout_prefix_cache = nil
local function timeout_prefix(seconds)
  if timeout_prefix_cache == nil then
    if M.which("timeout") then
      timeout_prefix_cache = "timeout"
    elseif M.which("gtimeout") then
      timeout_prefix_cache = "gtimeout"
    elseif M.which("perl") then
      timeout_prefix_cache = "perl"
    else
      timeout_prefix_cache = false
    end
  end
  local t = math.max(1, math.floor(tonumber(seconds) or 60))
  if timeout_prefix_cache == "timeout" or timeout_prefix_cache == "gtimeout" then
    return timeout_prefix_cache .. " -k 2 " .. t .. " "
  elseif timeout_prefix_cache == "perl" then
    return "perl -e 'alarm shift @ARGV; exec @ARGV or die qq(exec failed: $!\\n)' " .. t .. " "
  end
  return ""
end

-- Runs argv (a list; argv[1] is the binary, looked up on PATH). opts.timeout: seconds (default 60).
-- opts.stderr: "merge" (default) puts stderr in output; "discard" drops it.
-- opts.max_output: stop reading (and close the pipe) after that many bytes; the result then has truncated = true.
-- Returns { code = exit status, output = stdout, timed_out = bool }. Raises if the binary is missing.
function M.run(argv, opts)
  opts = opts or {}
  assert(type(argv) == "table" and argv[1], "ChildProcess.run needs an argv list")
  local bin = M.which(argv[1])
  if not bin then
    if tostring(argv[1]):find("/", 1, true) then
      error("Executable not found or not executable: " .. tostring(argv[1]), 2)
    end
    error("Executable '" .. tostring(argv[1]) .. "' was not found on PATH", 2)
  end
  local parts = { shq(bin) }
  for i = 2, #argv do parts[#parts + 1] = shq(argv[i]) end
  local redir = opts.stderr == "discard" and " 2>/dev/null" or " 2>&1"
  local cmd = timeout_prefix(opts.timeout or 60) .. table.concat(parts, " ") .. redir
    .. " </dev/null; printf '\\n__LYN_EXIT__%d\\n' \"$?\""
  local p = io.popen(cmd, "r")
  if not p then error("Could not start " .. bin, 2) end
  local raw
  if opts.max_output then
    local chunks, size = {}, 0
    while true do
      local chunk = p:read(65536)
      if not chunk then break end
      size = size + #chunk
      if size > opts.max_output + 64 then
        p:close()
        return { code = -1, output = "", timed_out = false, truncated = true, binary = bin }
      end
      chunks[#chunks + 1] = chunk
    end
    raw = table.concat(chunks)
  else
    raw = p:read("*a") or ""
  end
  p:close()
  local body, code = raw:match("^(.*)\n__LYN_EXIT__(%d+)\n$")
  code = tonumber(code) or -1
  return {
    code = code,
    output = body or raw,
    -- coreutils timeout: 124 (or 137 after -k); perl alarm: 142 (128 + SIGALRM)
    timed_out = code == 124 or code == 137 or code == 142,
    binary = bin,
  }
end

function M.reset()
  which_cache = {}
  timeout_prefix_cache = nil
end

return M
