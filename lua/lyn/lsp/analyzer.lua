-- LSP 3.17 document analyzer for .lynl files: diagnostics, completions, hover, definitions, symbols.
local FileCompiler = require("lyn.compiler.file_compiler")
local CompileError = require("lyn.compiler.compile_error")
local BrowserFunctions = require("lyn.runtime.browser_functions")
local HostCheck = require("lyn.lsp.host_check")
local str = require("lyn.util.str")

local M = {}

local BUILTIN_DOCS = {
  context = { detail = "context(name, initial?)", doc = "Shared reactive state across components and pages." },
  live = { detail = "live(channel, initial?)", doc = "Subscribe to realtime server events for a channel or table." },
  call = { detail = "call(target, opts)", doc = "Fetch a URL or call a server function asynchronously: data, status, err, loading, run, progress, error_data (a 422's per-field errors), code (the HTTP status)." },
  navigate = { detail = "navigate(url)", doc = "SPA client-side navigation (falls back to Page.redirect on server)." },
  is_allowed = { detail = "is_allowed(permission_key)", doc = "Check RBAC permission for the current user (client + server)." },
  z_index = { detail = "z_index(layer_name)", doc = "Return the base z-index for a named layer (modal, popover, toast, tooltip...)." },
  z_index_next = { detail = "z_index_next(layer_name)", doc = "Allocate the next stacking z-index in the named layer." },
  db = { detail = "db(table_name)", doc = "Start a fluent SQL Query builder on the given table." },
  validate = { detail = "validate(data, rules)", doc = "Validate input data and raise HTTP 422 ValidationError on failure." },
  dispatch = { detail = "dispatch(job_name, payload, opts?)", doc = "Enqueue a durable background job on the SQL Queue." },
  ["@route"] = { detail = "-- @route('/path') or -- @route('POST', '/api/...')", doc = "Bind a page component or JSON/multipart endpoint to an HTTP route." },
  ["@auth"] = { detail = "-- @auth or -- @auth('ability')", doc = "Require authenticated user (and optional ability gate)." },
  ["@permission"] = { detail = "-- @permission('resource.action')", doc = "Enforce granular RBAC permission on page, endpoint, or RPC." },
  ["@admin"] = { detail = "-- @admin(group='...', type='table|stats|chart|log|detail|form|import|action')", doc = "Register a function in the Application Admin Console (/_lyn/admin)." },
  ["@rate_limit"] = { detail = "-- @rate_limit(max, decay_seconds)", doc = "Apply fixed-window per-IP rate limiting." },
  ["@service"] = { detail = "-- @service('name')", doc = "Assign an RPC function to a named microservice for --split mode." },
}

local HTML_TAGS = { "div", "span", "p", "h1", "h2", "h3", "section", "main", "header", "footer", "nav", "ul", "li", "a", "button", "input", "textarea", "select", "option", "form", "table", "thead", "tbody", "tr", "th", "td", "img", "label" }

-- Lyn's compiler first; a page that compiles is then checked by Lua itself (HostCheck): its syntax, and reads of
-- globals that nothing defines
-- (`open`: the files open in the editor, uri -> text, whose functions count before they are saved)
function M.diagnostics(text, uri, open)
  local file = HostCheck.uri_path(uri)
  local ok, res = pcall(FileCompiler.compile, text or "", { path = file or uri or "untitled.lynl" })
  if ok then
    local hok, diags = pcall(HostCheck.diagnostics, text or "", res.lua_code, file, open)
    return hok and diags or {}, res
  end
  local line, col, msg = 0, 0, tostring(res)
  if CompileError.is_error(res) then
    line = math.max(0, (res.line or 1) - 1)
    col = math.max(0, (res.col or 1) - 1)
    msg = res.message or msg
  end
  return {
    {
      range = {
        start = { line = line, character = col },
        ["end"] = { line = line, character = col + 1 },
      },
      severity = 1,
      source = "lynlua",
      message = msg,
    },
  }, nil
end

function M.document_symbols(text, uri)
  local symbols = {}
  local lines = str.split(text or "", "\n")
  for idx, line in ipairs(lines) do
    local name = line:match("^%s*function%s+([A-Za-z_][A-Za-z0-9_%.]*)%s*%(")
    if name then
      local is_comp = name:sub(1, 1):match("%u") ~= nil
      symbols[#symbols + 1] = {
        name = name,
        kind = is_comp and 5 or 12, -- Class for Component, Function for server fn
        range = {
          start = { line = idx - 1, character = 0 },
          ["end"] = { line = idx - 1, character = #line },
        },
        selectionRange = {
          start = { line = idx - 1, character = 0 },
          ["end"] = { line = idx - 1, character = #line },
        },
      }
    end
  end
  return symbols
end

local function word_at(text, line_idx, char_idx)
  local lines = str.split(text or "", "\n")
  local line = lines[line_idx + 1] or ""
  local pos = math.min(#line, math.max(1, char_idx + 1))
  local s = pos
  while s > 1 and line:sub(s - 1, s - 1):match("[%w_@]") do s = s - 1 end
  local e = pos
  while e <= #line and line:sub(e, e):match("[%w_]") do e = e + 1 end
  return line:sub(s, e - 1), line
end

function M.hover(text, line_idx, char_idx)
  local w = word_at(text, line_idx, char_idx)
  if w == "" then return nil end
  local info = BUILTIN_DOCS[w]
  if info then
    return {
      contents = {
        kind = "markdown",
        value = "```lua\n" .. info.detail .. "\n```\n\n" .. info.doc,
      },
    }
  end
  if BrowserFunctions.is_supported(w) then
    return {
      contents = {
        kind = "markdown",
        value = "```lua\n" .. w .. "(...)\n```\n\nLyn Lua browser-compatible helper function.",
      },
    }
  end
  return nil
end

function M.completions(text, line_idx, char_idx, workspace_docs)
  local lines = str.split(text or "", "\n")
  local line = lines[line_idx + 1] or ""
  local prefix = line:sub(1, char_idx)
  local items = {}

  if prefix:match("<[A-Za-z0-9_]*$") then
    for _, tag in ipairs(HTML_TAGS) do
      items[#items + 1] = { label = tag, kind = 10, detail = "HTML element" }
    end
    for _, doc_text in pairs(workspace_docs or {}) do
      for cname in doc_text:gmatch("function%s+([A-Z][A-Za-z0-9_]*)%s*%(") do
        items[#items + 1] = { label = cname, kind = 7, detail = "Lyn Component" }
      end
    end
    return items
  end

  if prefix:match("%-%-%s*@[A-Za-z_]*$") then
    for k, v in pairs(BUILTIN_DOCS) do
      if k:sub(1, 1) == "@" then
        items[#items + 1] = { label = k, kind = 14, detail = v.detail, documentation = v.doc }
      end
    end
    return items
  end

  for k, v in pairs(BUILTIN_DOCS) do
    if k:sub(1, 1) ~= "@" then
      items[#items + 1] = { label = k, kind = 3, detail = v.detail, documentation = v.doc }
    end
  end
  return items
end

function M.definition(text, uri, line_idx, char_idx, workspace_docs)
  local w = word_at(text, line_idx, char_idx)
  if w == "" then return nil end
  local docs = workspace_docs or { [uri] = text }
  for doc_uri, src in pairs(docs) do
    local lines = str.split(src, "\n")
    for idx, line in ipairs(lines) do
      if line:match("^%s*function%s+" .. w:gsub("(%W)", "%%%1") .. "%s*%(") then
        return {
          uri = doc_uri,
          range = {
            start = { line = idx - 1, character = 0 },
            ["end"] = { line = idx - 1, character = #line },
          },
        }
      end
    end
  end
  return nil
end

return M
