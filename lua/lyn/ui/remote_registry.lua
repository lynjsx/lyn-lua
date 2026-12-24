-- Components from a GitHub repository, for Studio's Remote Library and for scripts: lists them, shows their source, and
-- installs one into the project's components folder.
--
-- Everything is read at a commit, never at a branch name: the branch is resolved first, and the answers name the
-- commit, so what was looked at is what gets installed. lyn-ui.lock.json in the project's root says which commit and
-- which bytes each installed component came from.
--
-- What a repository says about itself is a stranger's text: only known fields are taken, as plain strings, and links
-- only when they are http(s).
local Outbound = require("lyn.http.outbound")
local UiKit = require("lyn.ui.ui_kit")
local SourceFile = require("lyn.compiler.source_file")
local crypto = require("lyn.util.crypto")
local fs = require("lyn.util.fs")
local json = require("lyn.util.json")
local str = require("lyn.util.str")

local M = {}

M.DEFAULT_REPO = "lynjsx/lua-component"
M.DEFAULT_BRANCH = "main"
M.LOCK_FILE = "lyn-ui.lock.json"
M.MAX_FILE_BYTES = 5242880 -- one file, registry.json or the list of a repository's files
M.MAX_ITEMS = 1000
M.CACHE_SECONDS = 300 -- a repository's list, in the project's cache folder
M.COMMIT_SECONDS = 60 -- which commit a branch is at

-- H-43: the organisation was renamed. GitHub sends its old name on only until someone else registers it, and then they
-- decide what these files say: settings and lock files with the old name mean the new one.
local RENAMED_REPOS = { ["lyn-framework/components"] = M.DEFAULT_REPO }

local BUNDLE_EXT = ".lyn-ui.json"

local fetcher = nil
local commits = {} -- "owner/repo@branch" -> { sha, time }

-- fn(url) -> { status, body }, instead of asking GitHub
function M.use_fetcher(fn)
  fetcher = fn
  commits = {}
end

function M.clear_cache() commits = {} end

local function fail(msg) error(msg, 0) end

-- ---------------------------------------------------------------------------------------------------------------
-- What may be asked for
-- ---------------------------------------------------------------------------------------------------------------

local function check_repo(repo)
  repo = str.trim(type(repo) == "string" and repo or "")
  if repo == "" then return M.DEFAULT_REPO end
  local owner, name = repo:match("^([A-Za-z0-9_.-]+)/([A-Za-z0-9_.-]+)$")
  -- (a "." or ".." would make it the URL of something else)
  if not owner or #repo > 200 or owner:find("^%.+$") or name:find("^%.+$") then
    fail("Invalid GitHub repository format '" .. str.log_safe(repo, 200) .. "' (expected owner/repo)")
  end
  return RENAMED_REPOS[repo:lower()] or repo
end

local function check_branch(branch)
  branch = str.trim(type(branch) == "string" and branch or "")
  if branch == "" then return M.DEFAULT_BRANCH end
  if #branch > 255 or branch:find("..", 1, true) or not branch:find("^[A-Za-z0-9_./-]+$") then
    fail("Invalid branch name: '" .. str.log_safe(branch, 200) .. "'")
  end
  return branch
end

local function is_commit(ref)
  return type(ref) == "string" and (#ref == 40 or #ref == 64) and ref:find("^%x+$") ~= nil
end
M.is_commit = is_commit

local function is_path(file)
  return type(file) == "string" and file ~= "" and #file <= 1000 and file:sub(1, 1) ~= "/"
    and not file:find("..", 1, true) and not file:find("[\\%c]")
end

local function is_bundle(file) return str.ends_with(file, BUNDLE_EXT) end
local function is_component(file) return is_path(file) and (SourceFile.is(file) or is_bundle(file)) end
local function is_asset(file) return is_component(file) or (is_path(file) and str.ends_with(file, ".md")) end

local function is_image(file)
  local ext = is_path(file) and file:lower():match("%.(%w+)$")
  return ext == "svg" or ext == "png" or ext == "jpg" or ext == "jpeg" or ext == "webp"
end

local function base_name(file) return is_bundle(file) and fs.basename(file, BUNDLE_EXT) or SourceFile.name(file) end

local function text(v, max)
  if type(v) == "number" then v = tostring(v) end
  if type(v) ~= "string" then return nil end
  return str.utf8_sanitize(v:sub(1, max or 2000))
end

-- (with null as a value: as nothing it would end a list)
local function decoded(body) return (json.decode(body, { null_value = json.null })) end

local function link(v)
  v = str.trim(text(v) or "")
  return v:match("^[Hh][Tt][Tt][Pp][Ss]?://[^%s\"'<>\\%c]+$")
end

-- ---------------------------------------------------------------------------------------------------------------
-- GitHub
-- ---------------------------------------------------------------------------------------------------------------

local function encoded(path)
  local parts = {}
  for part in path:gmatch("[^/]+") do parts[#parts + 1] = str.raw_url_encode(part) end
  return table.concat(parts, "/")
end

local function raw_url(repo, commit, file)
  return "https://raw.githubusercontent.com/" .. repo .. "/" .. commit .. "/" .. encoded(file)
end

local function fetch(url)
  local res
  for attempt = 1, 3 do
    local started, err = fs.hrtime_ms(), nil
    if fetcher then
      res = fetcher(url)
    else
      -- (redirects are never followed: a file and its commit come from GitHub itself or not at all)
      res, err = Outbound.get(url, {
        headers = { ["User-Agent"] = "lyn-studio", Accept = "application/vnd.github+json" },
        timeout = 8, max_bytes = M.MAX_FILE_BYTES,
      })
    end
    if type(res) == "table" and #tostring(res.body or "") > M.MAX_FILE_BYTES then
      fail(url .. " is larger than " .. M.MAX_FILE_BYTES .. " bytes")
    end
    local retry = not res or res.status == 502 or res.status == 503 or res.status == 504
    if not retry then break end
    -- What took long already isn't asked for again: the dev server answers nobody else meanwhile
    if fetcher or attempt == 3 or fs.hrtime_ms() - started > 2000 then
      if not res then fail("Failed to fetch " .. url .. (err and ": " .. err or "")) end
      break
    end
    fs.sleep_ms(150 * attempt)
  end
  return { status = tonumber(res.status) or 0, body = tostring(res.body or "") }
end

-- " (HTTP 403)", and what that usually means
local function status_note(status)
  if status == 403 or status == 429 then
    return " (HTTP " .. status .. "): GitHub answers 60 requests an hour from one address, try again later"
  end
  return " (HTTP " .. status .. ")"
end

-- The commit a branch, tag or commit names; nil when the repository has none of that name (or no commits at all)
function M.resolve_commit(repo, branch)
  repo, branch = check_repo(repo), check_branch(branch)
  if is_commit(branch) then return branch:lower() end
  local key = repo .. "@" .. branch
  local known = commits[key]
  if known and os.time() - known[2] < M.COMMIT_SECONDS then return known[1] end
  local res = fetch("https://api.github.com/repos/" .. repo .. "/commits/" .. encoded(branch))
  -- 404: no such repository or branch; 409: an empty repository; 422: no commit of that name
  if res.status == 404 or res.status == 409 or res.status == 422 then return nil end
  if res.status == 301 or res.status == 302 or res.status == 307 or res.status == 308 then
    fail(repo .. " has moved on GitHub: use its current owner/name")
  end
  local answer = res.status == 200 and json.decode(res.body) or nil
  local sha = type(answer) == "table" and answer.sha or nil
  if not is_commit(sha) then
    -- Not the branch name instead: then nothing would say which code was installed
    fail("Could not resolve " .. repo .. "@" .. branch .. " to a commit" .. status_note(res.status))
  end
  commits[key] = { sha:lower(), os.time() }
  return sha:lower()
end

-- ---------------------------------------------------------------------------------------------------------------
-- The list
-- ---------------------------------------------------------------------------------------------------------------

local function or_null(v) if v == nil then return json.null end return v end

local function make_item(repo, commit, f)
  return {
    name = f.name, version = f.version or "1.0.0", description = f.description or "", category = f.category,
    author = f.author, website = or_null(f.website), contributedAt = f.contributed_at or "",
    tags = json.array(f.tags or {}), file = f.file, demo = or_null(f.demo), docs = or_null(f.docs), faq = or_null(f.faq),
    image = or_null(f.image), imageUrl = f.image and raw_url(repo, commit, f.image) or json.null,
    kind = is_bundle(f.file) and "bundle" or "lyn",
  }
end

-- What the repository's registry.json lists
local function from_registry(repo, commit, data)
  local list = type(data.components) == "table" and data.components or data
  local items = json.array({})
  for _, entry in ipairs(list) do
    if #items >= M.MAX_ITEMS then break end
    entry = type(entry) == "table" and entry or {}
    local function path(key, allowed)
      local file = type(entry[key]) == "string" and entry[key]:gsub("^/+", "") or nil
      return file and allowed(file) and file or nil
    end
    local file = path("file", is_component)
    if file then
      local by = type(entry.contributor) == "table" and entry.contributor or {}
      local tags = {}
      for _, tag in ipairs(type(entry.tags) == "table" and entry.tags or {}) do
        if #tags < 50 then tags[#tags + 1] = text(tag, 100) end
      end
      items[#items + 1] = make_item(repo, commit, {
        name = text(entry.name, 200) or base_name(file), version = text(entry.version, 50),
        description = text(entry.description), category = text(entry.category, 100) or "General",
        author = text(by.name, 200) or text(entry.author, 200) or repo:match("^[^/]+"),
        website = link(by.website) or link(entry.website),
        contributed_at = text(by.date, 50) or text(entry.contributedAt, 50) or text(entry.date, 50),
        tags = tags, file = file, demo = path("demo", is_asset), docs = path("docs", is_asset),
        faq = path("faq", is_asset), image = path("image", is_image),
      })
    end
  end
  return items
end

local SECTIONS = { component = { "file", is_component }, demo = { "demo", is_asset }, docs = { "docs", is_asset },
  faq = { "faq", is_asset }, preview = { "image", is_image } }

-- What a repository without a registry.json has, from the paths of its files:
-- components/[Category/]Name/{component,demo,docs,faq,preview}/..., and component files anywhere else
local function from_tree(repo, commit, paths)
  local owner = repo:match("^[^/]+")
  local groups, by_key, alone = {}, {}, {}
  for _, path in ipairs(paths) do
    local segments = str.split(path, "/")
    local first = segments[1] == "components" and 2 or 1
    local group, section, category
    if first == 2 and #segments >= 5 and SECTIONS[segments[4]] then
      group, section, category = segments[3], segments[4], str.humanize(segments[2])
    elseif #segments >= first + 2 and SECTIONS[segments[first + 1]] then
      group, section, category = segments[first], segments[first + 1], "Components"
    end
    if group and group:find("^[%w_-]+$") then
      local key = category .. "/" .. group
      local g = by_key[key]
      if not g then
        g = { name = group, category = category }
        by_key[key] = g
        groups[#groups + 1] = g
      end
      local slot, allowed = SECTIONS[section][1], SECTIONS[section][2]
      if g[slot] == nil and allowed(path) then g[slot] = path end
    elseif is_component(path) then
      alone[#alone + 1] = path
    end
  end

  local items = json.array({})
  for _, g in ipairs(groups) do
    if g.file and #items < M.MAX_ITEMS then
      local tags = { g.category:lower(), is_bundle(g.file) and "bundle" or "lyn" }
      for _, slot in ipairs({ "demo", "docs", "faq" }) do
        if g[slot] then tags[#tags + 1] = slot end
      end
      g.description, g.author, g.website, g.tags =
        "Component package from " .. repo, owner, "https://github.com/" .. owner, tags
      items[#items + 1] = make_item(repo, commit, g)
    end
  end
  for _, file in ipairs(alone) do
    if #items >= M.MAX_ITEMS then break end
    local dir = file:match("([^/]+)/[^/]+$")
    local category = dir and (dir:sub(1, 1):upper() .. dir:sub(2)) or "General"
    items[#items + 1] = make_item(repo, commit, {
      name = base_name(file), description = "Component from " .. repo .. " (" .. file .. ")", category = category,
      author = owner, website = "https://github.com/" .. owner, tags = { category:lower(), is_bundle(file) and "bundle" or "lyn" }, file = file,
    })
  end
  return items
end

local function result_of(repo, branch, commit, source, items)
  local categories, tags = {}, {}
  for _, item in ipairs(items) do
    if item.category ~= "" then categories[item.category] = true end
    for _, tag in ipairs(item.tags) do
      local t = str.trim(tag):lower()
      if t ~= "" then tags[t] = true end
    end
  end
  local function sorted(set)
    local out = str.keys(set)
    table.sort(out)
    return json.array(out)
  end
  return {
    repo = repo, branch = branch, commit = or_null(commit), source = source, empty = #items == 0, cached = false,
    categories = sorted(categories), tags = sorted(tags), items = json.array(items),
  }
end

local function read_cache(path)
  local st = path and fs.stat(path)
  local age = st and os.time() - st.mtime
  if not age or age < 0 or age >= M.CACHE_SECONDS then return nil end
  local data = json.decode(fs.read_file(path) or "", { null_value = json.null })
  if type(data) ~= "table" or type(data.items) ~= "table" then return nil end
  data.cached = true
  return data
end

-- The components of a repository: { repo, branch, commit, source, empty, cached, categories, tags, items }. A
-- repository or branch that doesn't exist, or is empty, has none. Raises when GitHub can't be asked.
function M.list(project, repo, branch, refresh)
  repo, branch = check_repo(repo), check_branch(branch)
  local cache = project and fs.join(project.cache_dir, "remote-ui-" .. crypto.sha256(repo .. "@" .. branch) .. ".json")
  local kept = not refresh and read_cache(cache)
  if kept then return kept end

  local function done(commit, source, items)
    local result = result_of(repo, branch, commit, source, items)
    if cache then fs.write_atomic(cache, json.encode(result)) end -- (a folder that can't be written to: asked again)
    return result
  end
  if refresh then commits[repo .. "@" .. branch] = nil end
  local commit = M.resolve_commit(repo, branch)
  if not commit then return done(nil, "github", {}) end

  local registry = fetch(raw_url(repo, commit, "registry.json"))
  local data = registry.status == 200 and decoded(registry.body) or nil
  if type(data) == "table" then return done(commit, "registry.json", from_registry(repo, commit, data)) end

  local tree = fetch("https://api.github.com/repos/" .. repo .. "/git/trees/" .. commit .. "?recursive=1")
  if tree.status == 404 or tree.status == 409 then return done(commit, "github", {}) end
  if tree.status ~= 200 then fail("Could not query GitHub repository " .. repo .. status_note(tree.status)) end
  local answer = decoded(tree.body)
  if type(answer) ~= "table" then fail("Could not query GitHub repository " .. repo .. ": its answer isn't JSON") end
  local paths = {}
  for _, node in ipairs(type(answer.tree) == "table" and answer.tree or {}) do
    if type(node) == "table" and node.type == "blob" and is_path(node.path) then paths[#paths + 1] = node.path end
  end
  return done(commit, "github-tree", from_tree(repo, commit, paths))
end

-- ---------------------------------------------------------------------------------------------------------------
-- One file
-- ---------------------------------------------------------------------------------------------------------------

-- A file as it is at a commit: { file, kind = "lyn"|"markdown"|"bundle", source, bundle, repo, branch, commit, url,
-- sha256 }. branch may be a commit.
function M.preview(repo, branch, file)
  repo, branch = check_repo(repo), check_branch(branch)
  file = type(file) == "string" and file:gsub("^/+", "") or ""
  if not is_asset(file) then fail("Invalid remote component file path: '" .. str.log_safe(file, 200) .. "'") end
  local commit = M.resolve_commit(repo, branch)
  if not commit then fail(repo .. " has no branch or commit '" .. branch .. "'") end

  local url = raw_url(repo, commit, file)
  local res = fetch(url)
  if res.status >= 500 then
    -- The file server has a bad moment: GitHub's API has the same file
    local api = fetch("https://api.github.com/repos/" .. repo .. "/contents/" .. encoded(file) .. "?ref=" .. commit)
    local answer = api.status == 200 and json.decode(api.body) or nil
    local content = type(answer) == "table" and type(answer.content) == "string"
      and crypto.base64_decode((answer.content:gsub("%s", ""))) or nil
    if content then res = { status = 200, body = content } end
  end
  if res.status ~= 200 then fail("Could not fetch " .. file .. " from " .. repo .. status_note(res.status)) end

  local out = { file = file, kind = "lyn", source = res.body, bundle = json.null, repo = repo, branch = branch,
    commit = commit, url = url, sha256 = crypto.sha256(res.body) }
  if is_bundle(file) then
    out.kind = "bundle"
    local bundle = json.decode(res.body)
    if type(bundle) == "table" then
      out.bundle = bundle
      if type(bundle.source) == "string" then out.source = bundle.source end
    end
  elseif str.ends_with(file, ".md") then
    out.kind = "markdown"
  end
  return out
end

-- ---------------------------------------------------------------------------------------------------------------
-- Installing
-- ---------------------------------------------------------------------------------------------------------------

local function read_lock(path)
  local raw = fs.read_file(path)
  if not raw and fs.exists(path) then fail("Cannot read " .. path) end
  if not raw or str.trim(raw) == "" then return { lockfileVersion = 1, components = {} } end
  local lock = json.decode(raw)
  local ok = type(lock) == "table" and type(lock.components) == "table"
  for key, entry in pairs(ok and lock.components or {}) do
    if type(key) ~= "string" or type(entry) ~= "table" then ok = false end
  end
  -- Never written over when it can't be read: it is the record of what was installed
  if not ok then fail(path .. " is not a Lyn UI lock file") end
  return { lockfileVersion = 1, components = lock.components }
end

-- Installs a component into the project: opts { file, repo, branch, commit, force }. With a commit, that one and not
-- where the branch is by now. Returns { path, name, namespace, commit, sha256, ... }.
function M.install(project, opts)
  opts = opts or {}
  local file = type(opts.file) == "string" and opts.file:gsub("^/+", "") or ""
  if not is_component(file) then
    fail("Only ." .. table.concat(SourceFile.EXTENSIONS, ", .") .. " or " .. BUNDLE_EXT .. " component files can be installed: '" .. str.log_safe(file, 200) .. "'")
  end
  local commit = opts.commit ~= "" and opts.commit or nil
  if commit and not is_commit(commit) then fail("Not a commit SHA: '" .. str.log_safe(commit, 80) .. "'") end
  local branch = check_branch(opts.branch)
  local got = M.preview(opts.repo, commit or branch, file)

  local lock_path = fs.join(project.root, M.LOCK_FILE)
  for _, entry in pairs(read_lock(lock_path).components) do
    if entry.repo == got.repo and entry.file == file and entry.commit == got.commit and entry.sourceSha256 ~= got.sha256 then
      fail(file .. " from " .. got.repo .. "@" .. got.commit .. " doesn't match the sha256 in " .. lock_path
        .. ": the download was changed on the way, nothing was installed")
    end
  end

  local done
  if got.kind == "bundle" then
    done = UiKit.install_bundle(project, got.bundle ~= json.null and got.bundle or got.source, opts.force)
  else
    done = UiKit.write(project, base_name(file), got.source, opts.force)
  end
  if not done.ok then fail(done.error) end

  local entry = {
    repo = got.repo, branch = branch, commit = got.commit, file = file, url = got.url, sourceSha256 = got.sha256,
    sha256 = crypto.sha256(fs.read_file(done.path) or ""), installedAt = os.date("!%Y-%m-%dT%H:%M:%SZ"),
  }
  local held = fs.flock_lock(fs.join(project.cache_dir, "lyn-ui.flock")) -- two installs at once: both are in the file
  local ok, err = pcall(function()
    local lock = read_lock(lock_path)
    for _, ext in ipairs(SourceFile.EXTENSIONS) do -- (the file may have been renamed since)
      lock.components[SourceFile.without_extension(project:display(done.path)) .. "." .. ext] = nil
    end
    lock.components[project:display(done.path)] = entry
    if not fs.write_atomic(lock_path, json.encode(lock, { pretty = true }) .. "\n") then
      fail("Installed " .. done.path .. ", but could not write " .. lock_path)
    end
  end)
  if held then fs.flock_unlock(held) end
  if not ok then error(err, 0) end
  entry.path, entry.name, entry.namespace, entry.lockFile = done.path, done.name, done.namespace, lock_path
  return entry
end

-- What of lyn-ui.lock.json isn't as it was installed: path -> "missing" or "modified"
function M.verify_lock(project)
  local problems = {}
  for rel, entry in pairs(read_lock(fs.join(project.root, M.LOCK_FILE)).components) do
    local path = fs.join(project.root, rel)
    if not fs.is_file(path) and SourceFile.is(path) then path = SourceFile.target(fs.dirname(path), SourceFile.name(path)) end -- (renamed)
    local raw = fs.read_file(path)
    if not raw then
      problems[rel] = "missing"
    elseif crypto.sha256(raw) ~= entry.sha256 then
      problems[rel] = "modified"
    end
  end
  return problems
end

-- The name an item's file gets in the components folder
function M.installed_name(item)
  return UiKit.component_name(item.kind == "bundle" and item.name or base_name(item.file))
end

return M
