# File Uploads, Progress & Cloud Storage

Accepting file uploads safely is one of the easiest places for junior developers to accidentally introduce security holes (path traversal, spoofed MIME types, or huge payloads). Lyn Lua handles every piece out of the box with zero external dependencies: an RFC 7578 `multipart/form-data` parser, magic-byte image verification on `UploadedFile`, reactive 0-100% browser upload progress via `call()`, path-traversal-proof `LocalDisk` with signed temporary URLs, and a pure-Lua **AWS Signature Version 4** `S3Disk` client compatible with Amazon S3, Cloudflare R2, and MinIO.

## What You Will Learn

- How to parse and validate multipart uploads with `-- @param file UploadedFile` and `file:validate(...)`.
- How to show real 0-100% upload progress in a `.lynl` component using `call()`.
- How to configure named storage disks (`LocalDisk` and `S3Disk`) via `lyn.storage.storage`.
- How signed temporary download URLs work on both `LocalDisk` (HMAC-SHA256) and `S3Disk` (AWS SigV4 presigned URLs).
- How to test upload endpoints cleanly using `Storage.fake()` and `UploadedFile.fake()`.

## Step 1: Configure Storage Disks (`app/boot.lua`)

Configure one or more named disks in `app/boot.lua`:

```lua
-- app/boot.lua
local Storage = require("lyn.storage.storage")
local Env = require("lyn.config.env")
local fs = require("lyn.util.fs")

return function(project)
  -- .env is already loaded: Lyn reads it before App.new's checks and before this file runs
  Storage.configure({
    default = "local",
    disks = {
      ["local"] = {
        driver = "local",
        root = fs.join(project.root, "storage", "uploads"),
        url_prefix = "/storage",
      },
      ["s3"] = {
        driver = "s3",
        bucket = Env.get("S3_BUCKET", "my-app-uploads"),
        region = Env.get("S3_REGION", "us-east-1"),
        endpoint = Env.get("S3_ENDPOINT", "https://s3.us-east-1.amazonaws.com"),
        access_key = Env.get("S3_ACCESS_KEY", ""),
        secret_key = Env.get("S3_SECRET_KEY", ""),
        path_style = true, -- set true for MinIO / R2 / custom S3 endpoints
        prefix = "uploads",
      },
    },
  })
end
```

### File Permissions on `LocalDisk`

`LocalDisk` creates files readable by your app's user only (`0600`) in folders only it can open (`0700`), because uploads often hold private documents. Existing folders keep their mode. If another program must read the files directly, for example nginx serving `storage/public` without going through Lyn, pass the modes you need (Lua has no octal literals, so use `tonumber("644", 8)`):

```lua
Storage.configure({
  disks = {
    ["public"] = {
      driver = "local",
      root = fs.join(project.root, "storage", "public"),
      url_prefix = "/files",
      file_mode = tonumber("644", 8), -- rw-r--r--
      dir_mode = tonumber("755", 8),  -- rwxr-xr-x
    },
  },
})
```

Sessions, rate-limit buckets and token revocations follow the same `0600`/`0700` rule.

### Cloudflare R2 & MinIO Configuration

Because `S3Disk` implements pure-Lua AWS SigV4 (`AWS4-HMAC-SHA256`), switching from AWS S3 to Cloudflare R2 or local MinIO only changes `endpoint` and `region`:

- **Cloudflare R2**: `region = "auto"`, `endpoint = "https://<ACCOUNT_ID>.r2.cloudflarestorage.com"`, `path_style = true`.
- **Local MinIO**: `region = "us-east-1"`, `endpoint = "http://127.0.0.1:9000"`, `path_style = true`.

## Step 2: Build a Validated Multipart Upload Endpoint

Annotate a lowercase server function with `-- @route('POST', ...)` and `-- @param file UploadedFile` (or `?UploadedFile` if optional). `lyn.routing.endpoints` parses the RFC 7578 `multipart/form-data` request automatically and binds an `UploadedFile` instance:

```lua
-- ui/api/uploads.lynl
local Storage = require("lyn.storage.storage")

-- @route('POST', '/api/tasks/{id}/attachments')
-- @auth
-- @param id int
-- @param file UploadedFile
function api_upload_attachment(id, file)
  local task = db("tasks"):find(id)
  if not task then
    RpcError.raise("Task not found", 404)
  end

  -- Enforce size, extension, MIME, and (optionally) real image magic bytes!
  -- Raises HTTP 422 ValidationError automatically if any rule fails.
  file:validate({
    field = "file",
    max_bytes = 5 * 1024 * 1024, -- 5 MiB
    min_bytes = 1,
    allowed_extensions = { "png", "jpg", "jpeg", "webp", "pdf", "csv" },
    -- compared with the type found in the content (file:safe_content_type()), not the client's label
    allowed_mimes = { "image/png", "image/jpeg", "image/webp", "application/pdf", "text/csv" },
    -- Set image = true when ONLY real PNG/JPEG/GIF/WebP files are allowed:
    -- image = true,
  })

  -- Generates a random 32-hex filename inside attachments/task_<id>/ to avoid collisions
  local stored_path = file:store("attachments/task_" .. tostring(id))

  local aid = db("task_attachments"):insert_get_id({
    task_id = id,
    filename = file.name,
    storage_path = stored_path,
    mime_type = file.mime_type,
    size_bytes = file.size,
  })

  return {
    ok = true,
    attachment = db("task_attachments"):find(aid),
    download_url = Storage.temporary_url(stored_path, 600), -- valid for 10 minutes
  }
end
```

### `UploadedFile` Properties & Methods (`lyn.http.uploaded_file`)

| Member | Description |
| --- | --- |
| `file.name` | Sanitized client filename (directory separators, NULs, and newlines stripped) |
| `file.mime_type` | MIME type **the client declared** in the multipart header (it can say anything; use `safe_content_type()` to decide how to serve the file) |
| `file.size` | Exact byte length of uploaded content |
| `file:contents()` / `file:bytes()` | Returns raw binary string |
| `file:extension()` | Lowercase file extension without leading dot (e.g. `"png"`) |
| `file:detect_image_mime()` | Inspects binary magic headers for PNG, JPEG, GIF87a/89a, and RIFF/WEBP |
| `file:validate(opts)` | Checks `max_bytes`, `min_bytes`, `allowed_extensions`, `allowed_mimes` (against the content's type), `image = true`; throws HTTP `422` `ValidationError` |
| `file:safe_extension()` / `file:safe_content_type()` | Extension and type from the **content** (images, PDF, zip documents, plain text), else `bin` / `application/octet-stream` |
| `file:store(dir, disk_name, custom_name)` | Stores on `Storage.disk(disk_name)` as `<random hex>.<safe_extension>` (or a cleaned `custom_name`) with the safe content type, and returns relative path |
| `file:move_to(dest_path)` | Atomically writes file directly to `dest_path` |

### How `store()` Names Files

A file name and a MIME type are just text the browser sends, so an attacker can upload an HTML page with a `<script>` called `photo.png`. If your server later serves it as `text/html` from your domain, the script runs with your visitors' cookies. That is why `store()` never trusts the name or the declared type:

- The **name** is random hex (`9f2c...e1.png`), so uploads can't collide or overwrite each other.
- The **extension and type come from the bytes** (`safe_extension()` / `safe_content_type()`): PNG, JPEG, GIF and WebP images and PDF are recognised by their magic bytes; zip-based documents (`.docx`, `.xlsx`, ...) keep their extension; `.txt`, `.csv`, `.tsv`, `.md`, `.log` and `.json` keep theirs only when the content isn't markup. Everything else (HTML, SVG, XML, scripts, unknown) becomes `.bin` with `application/octet-stream`, which browsers download instead of running.

```lua
local UploadedFile = require("lyn.http.uploaded_file")
local png_bytes = "\137PNG\r\n\26\n" .. string.rep("\0", 20)

UploadedFile.new({ name = "avatar.html", data = png_bytes }):safe_extension()       -- "png"
UploadedFile.new({ name = "photo.png", data = "<html><script>" }):safe_extension()  -- "bin"
UploadedFile.new({ name = "people.csv", data = "a,b\n1,2\n" }):safe_content_type()  -- "text/csv"
```

`custom_name` (the third argument of `store`) is reduced to a safe base name: folders, control characters and leading dots are removed, so `"../../.bashrc"` becomes `"bashrc"`. It keeps the extension you give it, so build it from the content: `file:store("avatars", nil, "user_" .. id .. "." .. file:safe_extension())`.

`allowed_mimes` in `validate()` compares the type found in the content, `file:safe_content_type()`: an HTML page sent as `image/png` is `application/octet-stream` there and is refused, and a real PNG the browser labelled `application/octet-stream` passes. The types it can find are `image/png`, `image/jpeg`, `image/gif`, `image/webp`, `application/pdf`, `application/zip`, the Office and OpenDocument types (`application/vnd.openxmlformats-officedocument.wordprocessingml.document`, ...; from a zip with that extension), `application/epub+zip`, `text/plain`, `text/csv`, `text/tab-separated-values`, `application/json` (from a text file with that extension that doesn't look like markup), and `application/octet-stream` for everything else. The type the client sent stays in `file.mime_type`, as a label only.

In a multipart form, as in a urlencoded form or a query string, repeated `tags[]` fields arrive as one list (`tags`), and a plain `tags` field sent before them becomes the list's first value. A repeated field without `[]` keeps its last value.

## Step 3: Reactive 0-100% Upload Progress with `call()`

When you bind the 6th destructured slot (`progress`) of `call()`, Lyn Lua's browser runtime (`runtime/call.js`) automatically uses `XMLHttpRequest` with `xhr.upload.onprogress` and wraps a `File`/`Blob` argument in `FormData` automatically:

```lua
-- ui/components/AttachmentUploader.lynl
function AttachmentUploader(taskId)
  local data, status, err, loading, upload, progress = call("/api/tasks/" .. tostring(taskId) .. "/attachments", {
    method = "POST",
    lazy = true,
  })

  local function onPick(e)
    local f = e.target.files and e.target.files[1]
    if f then
      upload(f)
    end
  end

  return (
    <div class="uploader">
      <label>
        <span>Attach File: </span>
        <input type="file" onChange={onPick} disabled={loading} />
      </label>
      {loading and (
        <div>
          <progress value={progress} max="100"></progress>
          <span> {progress}%</span>
        </div>
      ) or nil}
      {err and <p class="error">{err}</p> or nil}
      {status == "success" and data and (
        <p>Uploaded <strong>{data.attachment.filename}</strong> ({data.attachment.size_bytes} bytes)</p>
      ) or nil}
    </div>
  )
end
```

## Working with `Storage`, `LocalDisk` & `S3Disk`

All disk operations share one clean API (calling `Storage.<op>` uses the default disk; calling `Storage.disk("s3"):<op>` targets a named disk):

```lua
local Storage = require("lyn.storage.storage")

-- Write, read, check, size, list, copy, move, delete
Storage.put("reports/q4.csv", "id,total\n1,420\n")
local exists = Storage.exists("reports/q4.csv")       -- true
local bytes  = Storage.get("reports/q4.csv")          -- string or nil
local size   = Storage.size("reports/q4.csv")         -- integer bytes
local files  = Storage.files("reports")               -- sorted list of relative paths
Storage.disk("local"):copy("reports/q4.csv", "archive/q4.csv")
Storage.disk("local"):move("archive/q4.csv", "archive/2026-q4.csv")
Storage.delete("reports/q4.csv")

-- Public & time-limited signed URLs
local pub_url  = Storage.url("avatars/1.png")
local temp_url = Storage.temporary_url("reports/q4.csv", 300) -- expires in 5 min

-- S3 / R2 direct presigned PUT URL (for browser direct-to-S3 uploads, max 7 days / 604800s)
local put_url = Storage.disk("s3"):temporary_url("videos/demo.mp4", 900, "PUT")
```

### Serving Signed `LocalDisk` Downloads Safely

Never expose raw private upload directories directly under `public/`. Instead, store private files under `storage/uploads` and verify signed URLs in a dedicated download route. Stored paths have slashes (`attachments/task_7/<name>.csv`), so the route takes the rest of the URL with a catch-all `{path*}` parameter (`{path}` matches one segment only):

```lua
local Storage = require("lyn.storage.storage")
local Response = require("lyn.http.response")

-- @route('GET', '/storage/{path*}')
-- @param path string
-- @param req Request
function download_signed_file(path, req)
  local disk = Storage.disk("local")
  if not disk:verify_temporary_url(path, req.query.expires, req.query.sig) then
    RpcError.raise("Link expired or invalid signature", 403)
  end
  local bytes = disk:get(path)
  if not bytes then RpcError.raise("File not found", 404) end
  return Response.new(200, {
    ["Content-Type"] = "application/octet-stream",
    ["Content-Disposition"] = 'attachment; filename="' .. path:gsub(".*/", "") .. '"',
  }, bytes)
end
```

## Built-In Security Guarantees

- **Path traversal blocked**: `LocalDisk:_normalize_key` rejects `..`, `.`, empty paths, and NUL bytes (`%z`).
- **Symlink escape blocked**: `LocalDisk:_resolve` canonicalizes both root and parent paths with `realpath` and refuses reads or writes escaping the configured disk root.
- **Timing-safe signatures**: `verify_temporary_url` uses `crypto.timing_safe_equal` against an HMAC with a key derived from `APP_KEY` for storage URLs only.
- **Private by default**: `LocalDisk` creates files `0600` in `0700` directories; pass `file_mode` / `dir_mode` when a web server reads them directly. `S3Disk` refuses keys with empty, `.` or `..` segments, backslashes or control characters.
- **`allowed_mimes` refuses a file you expected to pass**: it compares the type found in the content, so `image/jpg` never matches (write `image/jpeg`), and a format Lyn doesn't recognise is `application/octet-stream`. Check `file:safe_content_type()` in a test.
- **Magic-byte image inspection**: Passing `image = true` to `file:validate(...)` checks actual binary headers, not just a spoofable `.png` extension or `Content-Type` header.

## Testing Uploads Without Touching Real Disks or AWS

```lua
local Storage = require("lyn.storage.storage")
local UploadedFile = require("lyn.http.uploaded_file")

Storage.fake("local") -- a fresh private (0700) temp directory, removed by Storage.reset()
local fake_png = UploadedFile.fake("avatar.png", "\137PNG\r\n\26\nfakebody", "image/png")
fake_png:validate({ image = true, max_bytes = 1024 })
local rel = fake_png:store("avatars")
assert(Storage.exists(rel))
Storage.reset()
```

For `S3Disk`, pass a custom `sender = function(method, url, headers, body) return { status = 200, headers = {}, body = "" } end` option to verify exact AWS SigV4 signing offline!

## Common Mistakes & Troubleshooting

- **`Storage disk 'local' is not configured`**: Make sure `Storage.configure(...)` is called inside `app/boot.lua`.
- **Uploading files using `e.target.files[0]` instead of `e.target.files[1]`**: Remember Lua is 1-indexed! `e.target.files[1]` is the first file of the input's `FileList` in the browser.
- **An uploaded file was stored as `.bin`**: its content isn't one of the recognised types (or a text file contains markup). That is the protection working: serve it as a download. If you accept a type Lyn doesn't sniff, validate it yourself and pass a `custom_name`.
- **`Invalid storage key (empty, '.' or '..' segment)`** from `S3Disk`: keys can't contain `..`, `.` or empty segments (`a//b`), backslashes or control characters. Build keys from clean parts, for example `"avatars/" .. user.id .. ".png"`.
- **nginx returns `403` for files written by `LocalDisk`**: they are `0600`. Pass `file_mode` / `dir_mode` (see [File Permissions](#file-permissions-on-localdisk)).
- **Using raw `file.name` as the storage path**: Client filenames can collide or contain weird characters. Use `file:store("folder")` to generate a safe random hex filename automatically.

## Try It Yourself

Add an avatar upload endpoint (`POST /api/profile/avatar`) that validates `{ image = true, max_bytes = 2 * 1024 * 1024 }`, stores the image on `LocalDisk`, and displays upload progress with `<AttachmentUploader>`.

## Next Steps

- Send transactional HTML emails with `.lynl` templates in [Mail & Notifications](mail.md).
- Secure endpoints with sessions, OAuth 2.0 PKCE, and rate limiting in [Auth, Sessions, OAuth & Middleware](auth-and-middleware.md).
