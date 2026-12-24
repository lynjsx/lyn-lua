-- The error page of development: the .lynl file and line, its source, the stack, the SQL queries and the request's
-- headers, all without passwords.
--
-- Only a visitor at this computer sees it. `lynlua serve --host=0.0.0.0` and tunnels let others in too: they get a
-- plain page, and the details are in the terminal.
local Response = require("lyn.http.response")
local CompileError = require("lyn.compiler.compile_error")
local Env = require("lyn.config.env")
local Html = require("lyn.runtime.html")
local LocalVisitor = require("lyn.http.local_visitor")
local Mask = require("lyn.dev.mask")
local fs = require("lyn.util.fs")
local str = require("lyn.util.str")

local M = {}

-- Whether the visitor may see what an error tells: the rule of Lyn Studio without a guard, whatever the app's debug
-- setting says. dev_server: the app runs with hot reloading.
function M.is_allowed(req, dev_server)
  local dev = dev_server or require("lyn.runtime.server_registry").is_debug()
  return dev and req ~= nil and not Env.is_production() and LocalVisitor.is_local_request(req) or false
end

-- What everybody else gets for an error on a development server. It says nothing about it, only where the developer
-- finds it. (The title and the line breaks: a page that is open shows this text over itself, see errorText() in hmr.js.)
function M.plain(json_answer)
  if json_answer then
    return Response.json({ ok = false, error = "Internal Server Error" }, 500, { ["Cache-Control"] = "no-store" })
  end
  return Response.new(500, { ["Content-Type"] = "text/html; charset=utf-8", ["Cache-Control"] = "no-store" },
    '<!DOCTYPE html>\n<html lang="en">\n<head><meta charset="utf-8"><title>Lyn error</title></head>\n'
    .. "<body>\n<h1>Something went wrong</h1>\n<p>The details are in the terminal of the development server, and in a browser"
    .. " on the developer's own computer.</p>\n</body>\n</html>\n")
end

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
      .. Html.escape(Mask.secrets(lines[n] or "")) .. "</span></div>"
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

  msg = Mask.secrets(msg)

  if json_only or (req and req:expects_json()) then
    return Response.json({
      ok = false,
      error = msg,
      exception = err_class,
      file = file,
      line = line,
    }, 500, { ["Cache-Control"] = "no-store" })
  end

  local snippet = code_snippet(file, line, 8)
  local tb = traceback or debug.traceback(tostring(err_obj), 2)
  local frames = {}
  local fidx = 0
  for fline in tb:gmatch("[^\r\n]+") do
    local tr = str.trim(fline)
    if tr ~= "" and not tr:match("^stack traceback:") then
      frames[#frames + 1] = '<div class="frame"><span class="idx">#' .. tostring(fidx) .. '</span>'
        .. '<span class="fn">' .. Html.escape(Mask.secrets(tr)) .. '</span>'
        .. '<span class="loc"></span></div>'
      fidx = fidx + 1
    end
  end

  local hrows = {}
  if req and req.headers then
    local hkeys = str.keys(req.headers)
    table.sort(hkeys)
    for _, k in ipairs(hkeys) do
      hrows[#hrows + 1] = "<tr><td>" .. Html.escape(k) .. "</td><td>" .. Html.escape(Mask.header(k, req.headers[k])) .. "</td></tr>"
    end
  end

  local qrows = {}
  for _, q in ipairs(queries) do
    qrows[#qrows + 1] = '<div class="q"><code>' .. Html.escape(Mask.secrets(q.sql)) .. '</code><span class="meta">'
      .. tostring(q.durationMs or 0) .. " ms · " .. tostring(q.rows or 0) .. " rows</span></div>"
  end
  local queries_html = #qrows > 0 and table.concat(qrows) or '<p class="muted">No SQL queries executed.</p>'

  local req_line = req and (req.method .. " " .. Mask.secrets(Mask.url(req.uri))) or "GET /"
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
