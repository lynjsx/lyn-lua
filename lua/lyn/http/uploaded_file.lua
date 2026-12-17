-- Multipart UploadedFile abstraction + RFC 7578 multipart/form-data parser + validation + Storage::store().
local fs = require("lyn.util.fs")
local crypto = require("lyn.util.crypto")
local str = require("lyn.util.str")
local ValidationError = require("lyn.validation.validation_error")

local M = {}
M.__index = M

local IMAGE_SIGNATURES = {
  { mime = "image/png", magic = "\137PNG\r\n\26\n" },
  { mime = "image/jpeg", magic = "\255\216\255" },
  { mime = "image/gif", magic = "GIF87a" },
  { mime = "image/gif", magic = "GIF89a" },
  { mime = "image/webp", magic = "RIFF" },
}

M.MAX_PARTS = 1000 -- multipart parts per request (H-06)

-- A client file name made safe to show or reuse (H-29): no path, no control characters, no leading dots.
function M.sanitize_name(raw, fallback)
  local name = tostring(raw or ""):gsub(".*[/\\]", ""):gsub("[%z\1-\31\127]", ""):gsub("^[%.%s]+", "")
  name = str.rtrim(name)
  if #name > 200 then name = name:sub(1, 200) end
  if name == "" then name = fallback or "upload.bin" end
  return name
end

function M.new(opts)
  opts = opts or {}
  local data = tostring(opts.data or "")
  local name = M.sanitize_name(opts.name, "upload.bin")
  return setmetatable({
    is_uploaded_file = true,
    name = name,
    mime_type = tostring(opts.mime_type or opts.mimeType or "application/octet-stream"),
    size = #data,
    data = data,
    error_code = opts.error_code or 0,
  }, M)
end

function M.fake(name, data, mime_type)
  return M.new({
    name = name,
    data = data or "",
    mime_type = mime_type or "application/octet-stream",
  })
end

function M.is_upload(v)
  return type(v) == "table" and getmetatable(v) == M -- not a field: JSON could carry it
end

function M:contents()
  return self.data
end
M.bytes = M.contents

function M:move_to(dest_path)
  local ok, err = fs.write_atomic(dest_path, self.data)
  if not ok then error("Failed to save uploaded file: " .. tostring(err)) end
  return dest_path
end

function M:extension()
  local ext = fs.extname(self.name)
  return ext:sub(1, 1) == "." and ext:sub(2):lower() or ""
end

-- Client extensions kept when the content doesn't contradict them: plain data that browsers won't run.
local TEXT_EXTENSIONS = { txt = true, csv = true, tsv = true, md = true, log = true, json = true }
local ZIP_EXTENSIONS = { zip = true, docx = true, xlsx = true, pptx = true, odt = true, ods = true, odp = true, epub = true }

local function looks_like_markup(data)
  local head = data:sub(1, 1024):lower()
  return head:find("<%s*[%a!?/]") ~= nil
end

-- The extension to store an upload under, from its content, not its client name or MIME (H-29).
-- Images, PDF and zip-based documents are sniffed; plain-text names keep .txt/.csv/... unless the bytes look like
-- markup; anything else (HTML, SVG, XML, scripts, unknown) becomes "bin".
function M:safe_extension()
  local img = self:detect_image_mime()
  if img then
    return ({ ["image/png"] = "png", ["image/jpeg"] = "jpg", ["image/gif"] = "gif", ["image/webp"] = "webp" })[img]
  end
  local data = self.data
  if data:sub(1, 5) == "%PDF-" then return "pdf" end
  local ext = self:extension()
  if data:sub(1, 4) == "PK\3\4" then
    return ZIP_EXTENSIONS[ext] and ext or "zip"
  end
  if TEXT_EXTENSIONS[ext] and not data:find("%z") and not looks_like_markup(data) then
    return ext
  end
  return "bin"
end

-- A random server-side file name with the content-derived extension.
function M:safe_filename()
  return crypto.random_hex(16) .. "." .. self:safe_extension()
end

function M:is_valid()
  return self.error_code == 0
end

function M:detect_image_mime()
  for _, sig in ipairs(IMAGE_SIGNATURES) do
    if self.data:sub(1, #sig.magic) == sig.magic then
      if sig.mime == "image/webp" then
        if self.data:sub(9, 12) == "WEBP" then return sig.mime end
      else
        return sig.mime
      end
    end
  end
  return nil
end

function M:validate(opts)
  opts = opts or {}
  local field = opts.field or "file"
  local errs = {}

  if not self:is_valid() then
    errs[#errs + 1] = "File upload failed"
  end
  if opts.max_bytes and self.size > opts.max_bytes then
    errs[#errs + 1] = string.format("File exceeds maximum size of %d bytes", opts.max_bytes)
  end
  if opts.min_bytes and self.size < opts.min_bytes then
    errs[#errs + 1] = string.format("File must be at least %d bytes", opts.min_bytes)
  end
  if opts.allowed_extensions and #opts.allowed_extensions > 0 then
    local ext = self:extension()
    local ok = false
    for _, allowed in ipairs(opts.allowed_extensions) do
      if ext == tostring(allowed):lower():gsub("^%.", "") then ok = true; break end
    end
    if not ok then
      errs[#errs + 1] = "File extension '." .. ext .. "' is not allowed"
    end
  end
  if opts.allowed_mimes and #opts.allowed_mimes > 0 then
    local ok = false
    local low = self.mime_type:lower()
    for _, m in ipairs(opts.allowed_mimes) do
      if low == tostring(m):lower() then ok = true; break end
    end
    if not ok then
      errs[#errs + 1] = "MIME type '" .. self.mime_type .. "' is not allowed"
    end
  end
  if opts.image then
    if not self:detect_image_mime() then
      errs[#errs + 1] = "Uploaded file must be a valid PNG, JPEG, GIF, or WebP image"
    end
  end

  if #errs > 0 then
    error(ValidationError.new({ [field] = errs }), 0)
  end
  return self
end

function M:store(dir, disk_name, custom_name)
  local Storage = require("lyn.storage.storage")
  local fname = custom_name and M.sanitize_name(custom_name, nil) or self:safe_filename()
  if fname == "" or fname == nil then fname = self:safe_filename() end
  local rel = (dir and dir ~= "") and (dir:gsub("^/+", ""):gsub("/+$", "") .. "/" .. fname) or fname
  local disk = Storage.disk(disk_name)
  disk:put(rel, self.data, { content_type = self.mime_type })
  return rel
end

-- Parse RFC 7578 multipart/form-data body into (fields_table, files_table)
function M.parse_multipart(content_type, body)
  local fields = {}
  local files = {}
  if type(content_type) ~= "string" or type(body) ~= "string" then
    return fields, files
  end
  local boundary = content_type:match('boundary="([^"]+)"') or content_type:match("boundary=([^;%s]+)")
  if not boundary or boundary == "" then
    return fields, files
  end

  local delim = "--" .. boundary
  local pos = 1
  local len = #body
  local parts = 0

  while pos <= len do
    parts = parts + 1
    if parts > M.MAX_PARTS then
      error("Too many multipart parts (max " .. M.MAX_PARTS .. ")", 0)
    end
    local s, e = body:find(delim, pos, true)
    if not s then break end
    local after = e + 1
    if body:sub(after, after + 1) == "--" then break end -- closing boundary
    if body:sub(after, after + 1) == "\r\n" then after = after + 2
    elseif body:sub(after, after) == "\n" then after = after + 1 end

    local next_s = body:find("\r\n" .. delim, after, true)
    local sep_len = 2
    if not next_s then
      next_s = body:find("\n" .. delim, after, true)
      sep_len = 1
    end
    if not next_s then break end

    local part = body:sub(after, next_s - 1)
    pos = next_s + sep_len

    local hdr_end = part:find("\r\n\r\n", 1, true)
    local hsep = 4
    if not hdr_end then
      hdr_end = part:find("\n\n", 1, true)
      hsep = 2
    end
    if hdr_end then
      local hdr_raw = part:sub(1, hdr_end - 1)
      local part_body = part:sub(hdr_end + hsep)
      local disp = ""
      local part_ct = "application/octet-stream"
      for line in hdr_raw:gmatch("[^\r\n]+") do
        local k, v = line:match("^([^:]+):%s*(.*)$")
        if k then
          local lk = k:lower()
          if lk == "content-disposition" then disp = v
          elseif lk == "content-type" then part_ct = str.trim(v) end
        end
      end
      local field_name = disp:match('name="([^"]*)"')
      local filename = disp:match('filename="([^"]*)"')
      if field_name and field_name ~= "" then
        local is_multi = field_name:sub(-2) == "[]"
        local clean_key = is_multi and field_name:sub(1, -3) or field_name
        if filename then
          local uf = M.new({ name = filename, data = part_body, mime_type = part_ct })
          if is_multi then
            files[clean_key] = files[clean_key] or {}
            files[clean_key][#files[clean_key] + 1] = uf
          else
            files[clean_key] = uf
          end
        else
          if is_multi then
            fields[clean_key] = fields[clean_key] or {}
            fields[clean_key][#fields[clean_key] + 1] = part_body
          else
            fields[clean_key] = part_body
          end
        end
      end
    end
  end

  return fields, files
end

return M
