-- RFC 5322 email Message builder with RFC 2047 UTF-8 header encoding,
-- header injection rejection, .lynl HTML component rendering, and MIME attachments.
local crypto = require("lyn.util.crypto")
local str = require("lyn.util.str")

local M = {}
M.__index = M

local function assert_safe_header(val, label)
  local s = tostring(val or "")
  if s:find("[\r\n%z]") then
    error("Invalid newline/NUL character in email header '" .. tostring(label) .. "'")
  end
  return s
end

local function encode_header_word(s)
  s = assert_safe_header(s, "header")
  if s:match("^[%g ]*$") then return s end
  return "=?UTF-8?B?" .. crypto.base64_encode(s) .. "?="
end

-- One mailbox: no separators or brackets, at most one "@". A comma in an address from a form would otherwise add
-- recipients in the To header and in the Postmark / Mailgun recipient lists.
local function check_email(v, label)
  local s = str.trim(assert_safe_header(v, label))
  local _, ats = s:gsub("@", "")
  if s == "" or s:find('[%s%c,;<>()"\\]') or ats > 1 then
    error("Invalid email address in '" .. tostring(label) .. "'", 0)
  end
  return s
end

-- "a@b.c", or the single mailbox form "Name <a@b.c>". Returns { email =, name = }.
local function mailbox(v, name, label)
  local s = assert_safe_header(v, label)
  local shown, email = s:match("^([^<>]*)<([^<>]+)>%s*$")
  if shown then
    shown = str.trim(shown):gsub('^"(.*)"$', "%1")
    return { email = check_email(email, label), name = name or (shown ~= "" and shown or nil) }
  end
  return { email = check_email(s, label), name = name }
end

-- A display name as a phrase: anything but plain words is quoted, so it can't add an address of its own.
local function quote_phrase(s)
  if s:match("^[%w !#$%%&'*+/=?^_`{|}~-]*$") then return s end
  return '"' .. s:gsub('[\\"]', "\\%0") .. '"'
end

local function format_address(addr, raw_utf8)
  if type(addr) == "string" then addr = mailbox(addr, nil, "address") end
  local email = check_email(addr.email or addr[1] or "", "address")
  local name = addr.name or addr[2]
  if name and name ~= "" then
    name = assert_safe_header(name, "name")
    if raw_utf8 or name:match("^[%g ]*$") then
      name = quote_phrase(name)
    else
      name = encode_header_word(name)
    end
    return name .. " <" .. email .. ">"
  end
  return email
end
-- For JSON / form APIs: like a header, but with the name in plain UTF-8.
function M.api_address(addr)
  return format_address(addr, true)
end

local function strip_html(html)
  local s = tostring(html or "")
  s = s:gsub("<style[^>]*>.-</style>", ""):gsub("<script[^>]*>.-</script>", "")
  s = s:gsub("<br%s*/?>", "\n"):gsub("</p>", "\n\n"):gsub("</div>", "\n")
  s = s:gsub("<[^>]+>", "")
  s = str.decode_html_entities(s)
  s = s:gsub("[^\n]+", str.rtrim):gsub("\n\n\n+", "\n\n") -- "[ \t]+\n" was quadratic in runs of spaces
  return str.trim(s)
end

local function normalize_list(val, name)
  if type(val) == "string" then
    return { mailbox(val, name, "address") }
  end
  if type(val) == "table" then
    if val.email then return { mailbox(val.email, val.name, "address") } end
    local out = {}
    for _, item in ipairs(val) do
      if type(item) == "string" then
        out[#out + 1] = mailbox(item, nil, "address")
      elseif type(item) == "table" then
        out[#out + 1] = mailbox(item.email or item[1], item.name or item[2], "address")
      end
    end
    return out
  end
  return {}
end

function M.new()
  return setmetatable({
    _from = nil,
    _to = {},
    _cc = {},
    _bcc = {},
    _reply_to = nil,
    _subject = "",
    _text = nil,
    _html = nil,
    _attachments = {},
    _headers = {},
  }, M)
end

function M:from(email, name)
  self._from = mailbox(email, name and assert_safe_header(name, "from_name") or nil, "from")
  return self
end

function M:to(addr, name)
  for _, a in ipairs(normalize_list(addr, name)) do self._to[#self._to + 1] = a end
  return self
end

function M:cc(addr, name)
  for _, a in ipairs(normalize_list(addr, name)) do self._cc[#self._cc + 1] = a end
  return self
end

function M:bcc(addr, name)
  for _, a in ipairs(normalize_list(addr, name)) do self._bcc[#self._bcc + 1] = a end
  return self
end

function M:reply_to(email, name)
  self._reply_to = mailbox(email, name and assert_safe_header(name, "reply_to") or nil, "reply_to")
  return self
end

function M:subject(subj)
  self._subject = assert_safe_header(subj, "subject")
  return self
end

function M:text(body)
  self._text = tostring(body or "")
  return self
end

function M:html(body)
  self._html = tostring(body or "")
  if not self._text then
    self._text = strip_html(self._html)
  end
  return self
end

function M:component(name, props)
  local ComponentRegistry = require("lyn.runtime.component_registry")
  return self:html(tostring(ComponentRegistry.render(name, props or {})))
end

function M:attach(filename, content, content_type)
  self._attachments[#self._attachments + 1] = {
    filename = assert_safe_header(filename, "filename"),
    content = tostring(content or ""),
    content_type = assert_safe_header(content_type or "application/octet-stream", "content_type"),
  }
  return self
end

-- The addresses of a header's text: "a@b.c, "Doe, Ann" <ann@b.c>". A comma in quotes doesn't separate.
local function split_addresses(text)
  local out, from, quoted, i = {}, 1, false, 1
  while i <= #text do
    local c = text:sub(i, i)
    if c == "\\" and quoted then
      i = i + 1
    elseif c == '"' then
      quoted = not quoted
    elseif c == "," and not quoted then
      out[#out + 1] = text:sub(from, i - 1)
      from = i + 1
    end
    i = i + 1
  end
  out[#out + 1] = text:sub(from)
  local list = {}
  for _, one in ipairs(out) do
    one = str.trim(one)
    if one ~= "" then list[#list + 1] = one end
  end
  return list
end

-- Headers with a method of their own: written as text they would miss that method's work. A Bcc would be seen by
-- everyone and sent to nobody.
local OWN_METHOD = {
  to = function(self, v) return self:to(split_addresses(v)) end,
  cc = function(self, v) return self:cc(split_addresses(v)) end,
  bcc = function(self, v) return self:bcc(split_addresses(v)) end,
  ["reply-to"] = function(self, v) return self:reply_to(v) end,
  from = function(self, v) return self:from(v) end,
  subject = function(self, v) return self:subject(v) end,
}

function M:header(k, v)
  local name = str.trim(assert_safe_header(k, "header_key"))
  if not name:find("^[%w!#$%%&'*+.^_`|~-]+$") then error("Invalid email header name '" .. name .. "'") end
  v = assert_safe_header(v, name)
  local own = OWN_METHOD[name:lower()]
  if own then return own(self, v) end
  self._headers[name] = v
  return self
end

function M:all_recipients()
  local out = {}
  for _, a in ipairs(self._to) do out[#out + 1] = a.email end
  for _, a in ipairs(self._cc) do out[#out + 1] = a.email end
  for _, a in ipairs(self._bcc) do out[#out + 1] = a.email end
  return out
end

local function sorted_names(headers)
  local names = {}
  for name in pairs(headers) do names[#names + 1] = name end
  table.sort(names)
  return names
end

-- Returns a function that gives the headers after the addresses and the subject, { { name, value }, ... } in order: those
-- of the message to_mime() built since then, with its Date and Message-ID; the app's own when none was built, because an
-- HTTP API makes the message.
function M:note_headers()
  self._note = true
  return function()
    local out, built = {}, self._note
    self._note = nil
    if built == true then
      for _, name in ipairs(sorted_names(self._headers)) do out[#out + 1] = { name, self._headers[name] } end
      return out
    end
    local head, after_subject = built:sub(1, (built:find("\r\n\r\n", 1, true) or #built + 1) - 1) .. "\r\n", false
    for name, value in head:gmatch("([^:\r\n]+):[ \t]*([^\r\n]*)\r\n") do
      if after_subject then out[#out + 1] = { name, value } end
      after_subject = after_subject or name == "Subject"
    end
    return out
  end
end

function M:to_mime()
  local mime = self:_mime()
  if self._note then self._note = mime:sub(1, 65536) end
  return mime
end

function M:_mime()
  local lines = {}
  local function fmt_list(list)
    local p = {}
    for _, a in ipairs(list) do p[#p + 1] = format_address(a) end
    return table.concat(p, ", ")
  end
  if self._from then lines[#lines + 1] = "From: " .. format_address(self._from) end
  if #self._to > 0 then lines[#lines + 1] = "To: " .. fmt_list(self._to) end
  if #self._cc > 0 then lines[#lines + 1] = "Cc: " .. fmt_list(self._cc) end
  if self._reply_to then lines[#lines + 1] = "Reply-To: " .. format_address(self._reply_to) end
  lines[#lines + 1] = "Subject: " .. encode_header_word(self._subject)
  lines[#lines + 1] = "Date: " .. os.date("!%a, %d %b %Y %H:%M:%S +0000")
  lines[#lines + 1] = "Message-ID: <" .. crypto.uuid4() .. "@lyn.local>"
  lines[#lines + 1] = "MIME-Version: 1.0"
  for _, name in ipairs(sorted_names(self._headers)) do
    lines[#lines + 1] = name .. ": " .. self._headers[name]
  end

  local function chunk_b64(data)
    local b = crypto.base64_encode(data)
    local out = {}
    for i = 1, #b, 76 do out[#out + 1] = b:sub(i, i + 75) end
    return table.concat(out, "\r\n")
  end

  local has_att = #self._attachments > 0
  local has_both = self._html ~= nil and self._text ~= nil

  if not has_att and not has_both then
    if self._html then
      lines[#lines + 1] = "Content-Type: text/html; charset=UTF-8"
      lines[#lines + 1] = "Content-Transfer-Encoding: base64"
      lines[#lines + 1] = ""
      lines[#lines + 1] = chunk_b64(self._html)
    else
      lines[#lines + 1] = "Content-Type: text/plain; charset=UTF-8"
      lines[#lines + 1] = "Content-Transfer-Encoding: base64"
      lines[#lines + 1] = ""
      lines[#lines + 1] = chunk_b64(self._text or "")
    end
    return table.concat(lines, "\r\n")
  end

  local alt_boundary = "lyn_alt_" .. crypto.random_hex(8)
  local function build_body_part()
    if not has_both then
      local ct = self._html and "text/html" or "text/plain"
      return "Content-Type: " .. ct .. "; charset=UTF-8\r\nContent-Transfer-Encoding: base64\r\n\r\n"
        .. chunk_b64(self._html or self._text or "")
    end
    return table.concat({
      "Content-Type: multipart/alternative; boundary=\"" .. alt_boundary .. "\"",
      "",
      "--" .. alt_boundary,
      "Content-Type: text/plain; charset=UTF-8",
      "Content-Transfer-Encoding: base64",
      "",
      chunk_b64(self._text),
      "--" .. alt_boundary,
      "Content-Type: text/html; charset=UTF-8",
      "Content-Transfer-Encoding: base64",
      "",
      chunk_b64(self._html),
      "--" .. alt_boundary .. "--",
    }, "\r\n")
  end

  if not has_att then
    lines[#lines + 1] = build_body_part()
    return table.concat(lines, "\r\n")
  end

  local mix_boundary = "lyn_mix_" .. crypto.random_hex(8)
  lines[#lines + 1] = "Content-Type: multipart/mixed; boundary=\"" .. mix_boundary .. "\""
  lines[#lines + 1] = ""
  lines[#lines + 1] = "--" .. mix_boundary
  lines[#lines + 1] = build_body_part()
  for _, att in ipairs(self._attachments) do
    lines[#lines + 1] = "--" .. mix_boundary
    lines[#lines + 1] = "Content-Type: " .. att.content_type .. "; name=\"" .. att.filename:gsub('"', '') .. "\""
    lines[#lines + 1] = "Content-Disposition: attachment; filename=\"" .. att.filename:gsub('"', '') .. "\""
    lines[#lines + 1] = "Content-Transfer-Encoding: base64"
    lines[#lines + 1] = ""
    lines[#lines + 1] = chunk_b64(att.content)
  end
  lines[#lines + 1] = "--" .. mix_boundary .. "--"
  return table.concat(lines, "\r\n")
end

function M:to_table()
  local atts = {}
  for i, a in ipairs(self._attachments) do
    atts[i] = {
      filename = a.filename,
      content_b64 = crypto.base64_encode(a.content),
      content_type = a.content_type,
    }
  end
  return {
    from = self._from,
    to = self._to,
    cc = self._cc,
    bcc = self._bcc,
    reply_to = self._reply_to,
    subject = self._subject,
    text = self._text,
    html = self._html,
    attachments = atts,
    headers = self._headers,
  }
end

function M.from_table(t)
  local m = M.new()
  m._from = t.from
  m._to = t.to or {}
  m._cc = t.cc or {}
  m._bcc = t.bcc or {}
  m._reply_to = t.reply_to
  m._subject = t.subject or ""
  m._text = t.text
  m._html = t.html
  m._headers = t.headers or {}
  for _, a in ipairs(t.attachments or {}) do
    m._attachments[#m._attachments + 1] = {
      filename = a.filename,
      content = crypto.base64_decode(a.content_b64 or "") or "",
      content_type = a.content_type or "application/octet-stream",
    }
  end
  return m
end

return M
