-- Ignition-style developer error page matching Lyn\Dev\ErrorPage verbatim (dark GitHub/rose aesthetic).
-- Maps compiled Lua paths back to .lynl source files with code snippet, stack trace, SQL queries & redacted headers.
local Response = require("lyn.http.response")
local CompileError = require("lyn.compiler.compile_error")
local Html = require("lyn.runtime.html")
local fs = require("lyn.util.fs")
local str = require("lyn.util.str")

local M = {}

local REDACT_HEADERS = {
  cookie = true, authorization = true, ["x-csrf-token"] = true,
  ["x-api-key"] = true, ["proxy-authorization"] = true,
}

local function code_snippet(file_path, target_line, radius)
  if not file_path or not fs.is_file(file_path) then
    return '<div class="line"><span class="ln">-</span><span>Source file unavailable</span></div>'
  end
  local raw = fs.read_file(file_path) or ""
  local lines = str.split(raw:gsub("\r\n", "\n"), "\n")
  local start_l = math.max(1, (target_line or 1) - (radius or 8))
  local end_l = math.min(#lines, (target_line or 1) + (radius or 8))
  local out = {}
  for n = start_l, end_l do
    local cls = (n == target_line) and "line active" or "line"
    out[#out + 1] = '<div class="' .. cls .. '"><span class="ln">' .. tostring(n) .. '</span><span>'
      .. Html.escape(lines[n] or "") .. "</span></div>"
  end
  return table.concat(out)
end

-- traceback: the stack where the error was raised (App catches it with xpcall); the compiled Lua is named after
-- the .lynl file and keeps its lines, so its frames and the error's file:line are the source's.
-- json: answer JSON whatever the request accepts (an endpoint or RPC failed)
function M.render(err_obj, project, req, queries, traceback, json_only)
  queries = queries or {}
  local err_class = CompileError.is_error(err_obj) and "Lyn.Compiler.CompileError" or "LuaError"
  local msg = CompileError.is_error(err_obj) and err_obj.message or tostring(err_obj or "Internal Error")
  local file = ""
  local line = 1

  if CompileError.is_error(err_obj) then
    file = err_obj.source_path or ""
    line = err_obj.source_line or 1
    if file ~= "" and not fs.is_file(file) and project then
      local candidate = fs.join(project:base_dir(), file)
      if fs.is_file(candidate) then file = candidate end
    end
  else
    local f, l = msg:match("^([^:]+):(%d+):%s*")
    if f and l then
      file = (project and project:source_of_compiled(f)) or f
      line = tonumber(l) or 1
    end
  end
  if file ~= "" and not fs.is_file(file) and project then
    local candidate = fs.join(project:base_dir(), file)
    if fs.is_file(candidate) then file = candidate end
  end

  if json_only or (req and req:expects_json()) then
    return Response.json({
      ok = false,
      error = msg,
      exception = err_class,
      file = file,
      line = line,
    }, 500)
  end

  local snippet = code_snippet(file, line, 8)
  local tb = traceback or debug.traceback(tostring(err_obj), 2)
  local frames = {}
  local fidx = 0
  for fline in tb:gmatch("[^\r\n]+") do
    local tr = str.trim(fline)
    if tr ~= "" and not tr:match("^stack traceback:") then
      frames[#frames + 1] = '<div class="frame"><span class="idx">#' .. tostring(fidx) .. '</span>'
        .. '<span class="fn">' .. Html.escape(tr) .. '</span>'
        .. '<span class="loc"></span></div>'
      fidx = fidx + 1
    end
  end

  local hrows = {}
  if req and req.headers then
    local hkeys = str.keys(req.headers)
    table.sort(hkeys)
    for _, k in ipairs(hkeys) do
      local v = REDACT_HEADERS[k:lower()] and "••••••••" or req.headers[k]
      hrows[#hrows + 1] = "<tr><td>" .. Html.escape(k) .. "</td><td>" .. Html.escape(v) .. "</td></tr>"
    end
  end

  local qrows = {}
  for _, q in ipairs(queries) do
    qrows[#qrows + 1] = '<div class="q"><code>' .. Html.escape(q.sql) .. '</code><span class="meta">'
      .. tostring(q.durationMs or 0) .. " ms · " .. tostring(q.rows or 0) .. " rows</span></div>"
  end
  local queries_html = #qrows > 0 and table.concat(qrows) or '<p class="muted">No SQL queries executed.</p>'

  local req_line = req and (req.method .. " " .. req.uri) or "GET /"
  local loc = (file ~= "" and (file .. ":" .. tostring(line)) or "unknown")

  local html = '<!doctype html>\n<html lang="en">\n<head>\n<meta charset="utf-8">\n'
    .. '<meta name="viewport" content="width=device-width, initial-scale=1">\n'
    .. "<title>" .. Html.escape(err_class) .. " — Lyn Dev Error</title>\n"
    .. [[<style>
  :root{--bg:#0b0e11;--card:#12161c;--border:#262e38;--text:#e6edf3;--muted:#8b949e;--accent:#f43f5e;--code:#0d1117;--hl:rgba(244,63,94,.18)}
  *{box-sizing:border-box} body{margin:0;background:var(--bg);color:var(--text);font:14px/1.5 ui-sans-serif,system-ui,-apple-system,sans-serif}
  .wrap{max-width:1080px;margin:0 auto;padding:28px 20px 60px}
  .top{display:flex;justify-content:space-between;align-items:center;margin-bottom:16px;font-size:12px;color:var(--muted)}
  .badge{background:rgba(244,63,94,.15);color:#fda4af;border:1px solid rgba(244,63,94,.35);padding:3px 9px;border-radius:999px;font-weight:600}
  .studio-link{color:#93c5fd;text-decoration:none;font-weight:600} .studio-link:hover{text-decoration:underline}
  .hero{background:var(--card);border:1px solid var(--border);border-left:4px solid var(--accent);border-radius:10px;padding:20px 22px;margin-bottom:18px}
  .hero .cls{color:#fda4af;font-family:ui-monospace,SFMono-Regular,Menlo,monospace;font-size:13px}
  .hero h1{margin:6px 0 8px;font-size:21px;line-height:1.3;word-break:break-word}
  .hero .loc{color:var(--muted);font-family:ui-monospace,SFMono-Regular,Menlo,monospace;font-size:12px}
  .card{background:var(--card);border:1px solid var(--border);border-radius:10px;margin-bottom:16px;overflow:hidden}
  .card h2{margin:0;padding:12px 16px;font-size:13px;text-transform:uppercase;letter-spacing:.06em;color:var(--muted);border-bottom:1px solid var(--border)}
  .code{background:var(--code);font:13px/1.6 ui-monospace,SFMono-Regular,Menlo,monospace;overflow-x:auto;padding:8px 0}
  .line{display:flex;padding:0 16px;white-space:pre}
  .line.active{background:var(--hl);border-left:3px solid var(--accent);padding-left:13px}
  .ln{width:48px;color:#5b6e8c;user-select:none;flex-shrink:0}
  .frame{display:grid;grid-template-columns:40px 1fr auto;gap:12px;padding:9px 16px;border-bottom:1px solid var(--border);font-family:ui-monospace,SFMono-Regular,Menlo,monospace;font-size:12px}
  .frame:last-child{border-bottom:none}
  .idx{color:var(--muted)} .fn{color:#93c5fd} .loc{color:var(--muted)}
  table{width:100%;border-collapse:collapse;font-size:12px;font-family:ui-monospace,SFMono-Regular,Menlo,monospace}
  td{padding:8px 16px;border-bottom:1px solid var(--border);vertical-align:top} td:first-child{color:#93c5fd;width:220px}
  .q{display:flex;justify-content:space-between;gap:16px;padding:10px 16px;border-bottom:1px solid var(--border);font-family:ui-monospace,SFMono-Regular,Menlo,monospace;font-size:12px}
  .q .meta{color:var(--muted);white-space:nowrap} .muted{color:var(--muted);padding:12px 16px;margin:0}
</style>
</head>
<body>
<div class="wrap">
  <div class="top">
    <div><span class="badge">500</span> &nbsp;<code>]] .. Html.escape(req_line) .. [[</code></div>
    <a class="studio-link" href="/_lyn/studio">Open Lyn Studio →</a>
  </div>
  <div class="hero">
    <div class="cls">]] .. Html.escape(err_class) .. [[</div>
    <h1>]] .. Html.escape(msg) .. [[</h1>
    <div class="loc">]] .. Html.escape(loc) .. [[</div>
  </div>
  <div class="card">
    <h2>Source</h2>
    <div class="code">]] .. snippet .. [[</div>
  </div>
  <div class="card">
    <h2>Stack Trace</h2>
    ]] .. table.concat(frames) .. [[
  </div>
  <div class="card">
    <h2>SQL Queries</h2>
    ]] .. queries_html .. [[
  </div>
  <div class="card">
    <h2>Request Headers</h2>
    <table>]] .. table.concat(hrows) .. [[</table>
  </div>
</div>
</body>
</html>]]

  return Response.new(500, { ["Content-Type"] = "text/html; charset=utf-8", ["Cache-Control"] = "no-store" }, html)
end

return M
