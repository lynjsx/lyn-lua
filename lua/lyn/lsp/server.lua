-- LSP 3.17 JSON-RPC 2.0 server over Content-Length framed stdio (injectable reader/writer for tests).
local Analyzer = require("lyn.lsp.analyzer")
local json = require("lyn.util.json")
local Version = require("lyn.version")

local M = {}
M.__index = M

function M.new(opts)
  opts = opts or {}
  return setmetatable({
    documents = {},
    shutdown_requested = false,
    exited = false,
    write_fn = opts.write_fn or function(s) io.stdout:write(s); io.stdout:flush() end,
    read_fn = opts.read_fn,
  }, M)
end

function M.encode_frame(tbl)
  local body = json.encode(tbl)
  return "Content-Length: " .. tostring(#body) .. "\r\n\r\n" .. body
end

function M:send(tbl)
  self.write_fn(M.encode_frame(tbl))
end

function M:notify(method, params)
  self:send({ jsonrpc = "2.0", method = method, params = params })
end

function M:respond(id, result)
  self:send({ jsonrpc = "2.0", id = id, result = result == nil and json.null or result })
end

function M:publish_diagnostics(uri)
  local text = self.documents[uri]
  local diags = text and Analyzer.diagnostics(text, uri, self.documents) or {}
  self:notify("textDocument/publishDiagnostics", {
    uri = uri,
    diagnostics = json.array(diags),
  })
end

function M:handle_message(msg)
  if type(msg) ~= "table" then return end
  local method = msg.method
  local id = msg.id
  local params = msg.params or {}

  if method == "initialize" then
    self:respond(id, {
      capabilities = {
        textDocumentSync = 1,
        completionProvider = { triggerCharacters = { "<", "@", ".", ":" } },
        hoverProvider = true,
        definitionProvider = true,
        documentSymbolProvider = true,
      },
      serverInfo = { name = "lynlua-lsp", version = Version.VERSION },
    })
  elseif method == "initialized" then
    -- no-op notification
  elseif method == "shutdown" then
    self.shutdown_requested = true
    self:respond(id, json.null)
  elseif method == "exit" then
    self.exited = true
  elseif method == "textDocument/didOpen" then
    local td = params.textDocument or {}
    if td.uri then
      self.documents[td.uri] = td.text or ""
      self:publish_diagnostics(td.uri)
    end
  elseif method == "textDocument/didChange" then
    local td = params.textDocument or {}
    local changes = params.contentChanges or {}
    if td.uri and changes[#changes] and changes[#changes].text ~= nil then
      self.documents[td.uri] = changes[#changes].text
      self:publish_diagnostics(td.uri)
    end
  elseif method == "textDocument/didSave" then
    local td = params.textDocument or {}
    if td.uri then
      if params.text ~= nil then self.documents[td.uri] = params.text end
      self:publish_diagnostics(td.uri)
    end
  elseif method == "textDocument/didClose" then
    local td = params.textDocument or {}
    if td.uri then
      self.documents[td.uri] = nil
      self:notify("textDocument/publishDiagnostics", { uri = td.uri, diagnostics = json.array({}) })
    end
  elseif method == "textDocument/completion" then
    local td = params.textDocument or {}
    local pos = params.position or { line = 0, character = 0 }
    local items = Analyzer.completions(self.documents[td.uri] or "", pos.line, pos.character, self.documents)
    self:respond(id, json.array(items))
  elseif method == "textDocument/hover" then
    local td = params.textDocument or {}
    local pos = params.position or { line = 0, character = 0 }
    self:respond(id, Analyzer.hover(self.documents[td.uri] or "", pos.line, pos.character))
  elseif method == "textDocument/definition" then
    local td = params.textDocument or {}
    local pos = params.position or { line = 0, character = 0 }
    self:respond(id, Analyzer.definition(self.documents[td.uri] or "", td.uri, pos.line, pos.character, self.documents))
  elseif method == "textDocument/documentSymbol" then
    local td = params.textDocument or {}
    self:respond(id, json.array(Analyzer.document_symbols(self.documents[td.uri] or "", td.uri)))
  elseif id ~= nil then
    self:send({ jsonrpc = "2.0", id = id, error = { code = -32601, message = "Method not found: " .. tostring(method) } })
  end
end

-- Parse all complete Content-Length framed messages from a buffer and dispatch them.
function M:feed(stream_str)
  local pos = 1
  local n = #stream_str
  while pos <= n and not self.exited do
    local hdr_end = stream_str:find("\r\n\r\n", pos, true)
    if not hdr_end then break end
    local hdr = stream_str:sub(pos, hdr_end - 1)
    local len = tonumber(hdr:match("[Cc]ontent%-[Ll]ength:%s*(%d+)"))
    if not len then break end
    local body_start = hdr_end + 4
    local body_end = body_start + len - 1
    if body_end > n then break end
    local body = stream_str:sub(body_start, body_end)
    pos = body_end + 1
    local msg, err = json.decode(body)
    if not err and type(msg) == "table" then
      self:handle_message(msg)
    end
  end
  return pos
end

function M:run_stdio()
  while not self.exited do
    local header_len = nil
    while true do
      local line = io.stdin:read("*l")
      if not line then return end
      line = line:gsub("\r$", "")
      if line == "" then break end
      local cl = line:match("^[Cc]ontent%-[Ll]ength:%s*(%d+)$")
      if cl then header_len = tonumber(cl) end
    end
    if header_len and header_len > 0 then
      local body = io.stdin:read(header_len)
      if not body then return end
      local msg, err = json.decode(body)
      if not err and type(msg) == "table" then
        self:handle_message(msg)
      end
    end
  end
end

return M
