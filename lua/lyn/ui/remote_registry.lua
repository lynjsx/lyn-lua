-- Remote GitHub UI Component Registry (listing, pinned commit preview, demo rendering, and install).
local Outbound = require("lyn.http.outbound")
local FileCompiler = require("lyn.compiler.file_compiler")
local json = require("lyn.util.json")
local fs = require("lyn.util.fs")
local str = require("lyn.util.str")

local M = {}

-- H-43: the organisation was renamed; a setting with the old name is read as the new one.
local DEFAULT_REPO = "lynjsx/lua-component"
local RENAMED_REPOS = { ["lyn-framework/components"] = DEFAULT_REPO }
M.MAX_FILE_BYTES = 1048576 -- one component file or registry.json
M.MAX_ITEMS = 1000
M.DEFAULT_REPO = DEFAULT_REPO
local fetcher = nil
local cache = {}

function M.use_fetcher(fn)
  fetcher = fn
end

function M.clear_cache()
  cache = {}
end

local function valid_repo(repo)
  if type(repo) ~= "string" or #repo > 200 then return false end
  local owner, name = repo:match("^([A-Za-z0-9_.-]+)/([A-Za-z0-9_.-]+)$")
  -- "." and ".." segments would point the raw.githubusercontent.com URL at another repository
  return owner ~= nil and owner:find("^%.+$") == nil and name:find("^%.+$") == nil
end

local function repo_or_default(repo)
  repo = (repo and repo ~= "") and repo or DEFAULT_REPO
  return type(repo) == "string" and RENAMED_REPOS[repo:lower()] or repo
end

-- registry.json is written by whoever owns the repository: only plain strings, and links only over http(s).
local function text(v, max)
  if type(v) ~= "string" then return nil end
  return v:sub(1, max or 2000)
end

local function link(v)
  v = text(v, 2000)
  return v and v:match("^[Hh][Tt][Tt][Pp][Ss]?://[^%s\"'<>\\%c]+$") or nil
end

local function valid_ref(ref)
  return type(ref) == "string" and ref:match("^[A-Za-z0-9_./-]+$") ~= nil and not ref:find("..", 1, true)
end

local function valid_rel_path(p)
  if type(p) ~= "string" or p == "" or p:sub(1, 1) == "/" or p:find("..", 1, true) then return false end
  return p:match("^[A-Za-z0-9_./-]+$") ~= nil
end

local function fetch_url(url)
  if fetcher then return fetcher(url) end
  return (Outbound.get(url, { headers = { ["User-Agent"] = "lyn-lua-registry" }, max_bytes = M.MAX_FILE_BYTES }))
end

function M.list(project, repo, branch, force_refresh)
  repo = repo_or_default(repo)
  branch = (branch and branch ~= "") and branch or "main"
  if not valid_repo(repo) then return { error = "Invalid GitHub repository format (expected owner/repo)" } end
  if not valid_ref(branch) then return { error = "Invalid git branch or ref" } end

  local ckey = repo .. "@" .. branch
  if not force_refresh and cache[ckey] then
    return cache[ckey]
  end

  local raw_url = "https://raw.githubusercontent.com/" .. repo .. "/" .. branch .. "/registry.json"
  local res = fetch_url(raw_url)
  if not res or (res.status or 500) >= 400 then
    return {
      repo = repo,
      branch = branch,
      commit = branch,
      empty = true,
      items = json.array({}),
      categories = json.array({}),
      tags = json.array({}),
    }
  end

  if #tostring(res.body or "") > M.MAX_FILE_BYTES then return { error = "registry.json is too large" } end
  local dec, err = json.decode(res.body or "{}")
  if err or type(dec) ~= "table" then
    return { error = "Failed to parse registry.json: " .. tostring(err) }
  end

  local comp_dir = project and fs.join(project:source_dir(), "components") or nil
  local items = json.array({})
  local cat_set, tag_set = {}, {}
  for i, c in ipairs(type(dec.components) == "table" and dec.components or {}) do
    if i > M.MAX_ITEMS then break end
    if type(c) == "table" then
      local cat = text(c.category, 100) or "General"
      cat_set[cat] = true
      local item_tags = json.array({})
      for _, t in ipairs(type(c.tags) == "table" and c.tags or {}) do
        if type(t) == "string" and #item_tags < 50 then
          item_tags[#item_tags + 1] = t:sub(1, 100)
          tag_set[t:sub(1, 100)] = true
        end
      end
      local name = text(c.name, 200) or "Unnamed"
      local file = valid_rel_path(c.file) and c.file or ""
      local fname = fs.basename(file ~= "" and file or (name .. ".lynl"))
      items[#items + 1] = {
        name = name,
        version = text(c.version, 50) or "1.0.0",
        category = cat,
        description = text(c.description) or "",
        tags = item_tags,
        file = file,
        demo = valid_rel_path(c.demo) and c.demo or nil,
        docs = text(c.docs, 200000),
        faq = type(c.faq) == "table" and c.faq or text(c.faq, 200000),
        author = text(c.author, 200),
        website = link(c.website),
        contributedAt = text(c.contributedAt, 50),
        imageUrl = link(c.imageUrl),
        installed = comp_dir ~= nil and fs.is_file(fs.join(comp_dir, fname)),
      }
    end
  end

  local categories = json.array(str.keys(cat_set)); table.sort(categories)
  local tags = json.array(str.keys(tag_set)); table.sort(tags)

  local result = {
    repo = repo,
    branch = branch,
    commit = valid_ref(dec.commit) and dec.commit or branch,
    empty = #items == 0,
    items = items,
    categories = categories,
    tags = tags,
  }
  cache[ckey] = result
  return result
end

function M.preview(repo, branch, file)
  repo = repo_or_default(repo)
  branch = (branch and branch ~= "") and branch or "main"
  if not valid_repo(repo) or not valid_ref(branch) or not valid_rel_path(file) then
    return { error = "Invalid repository, ref, or file path" }
  end
  local url = "https://raw.githubusercontent.com/" .. repo .. "/" .. branch .. "/" .. file
  local res = fetch_url(url)
  if not res or (res.status or 500) >= 400 then
    return { error = "Could not fetch " .. file .. " from " .. repo }
  end
  if #tostring(res.body or "") > M.MAX_FILE_BYTES then return { error = file .. " is too large" } end
  local is_md = file:lower():sub(-3) == ".md"
  return {
    file = file,
    kind = is_md and "markdown" or "code",
    source = res.body or "",
  }
end

function M.install(project, opts)
  opts = opts or {}
  local repo = repo_or_default(opts.repo)
  local ref = (opts.commit and opts.commit ~= "") and opts.commit or ((opts.branch and opts.branch ~= "") and opts.branch or "main")
  local file = opts.file or ""
  if not valid_repo(repo) or not valid_ref(ref) or not valid_rel_path(file) then
    return { ok = false, error = "Invalid repository, ref, or file path" }
  end
  local prev = M.preview(repo, ref, file)
  if prev.error then return { ok = false, error = prev.error } end
  local base = fs.basename(file):gsub("%.lyn$", ".lynl")
  if not base:match("%.lynl$") then base = base .. ".lynl" end
  local target_dir = fs.join(project:source_dir(), "components")
  local target_path = fs.join(target_dir, base)
  if fs.is_file(target_path) and not opts.force then
    return { ok = false, error = "Component already exists at " .. target_path }
  end
  fs.mkdir_p(target_dir)
  fs.write_atomic(target_path, prev.source)
  return {
    ok = true,
    path = target_path,
    namespace = "ui.components",
    commit = ref,
  }
end

function M.render_demo(repo, branch, comp_file, demo_file)
  local cprev = M.preview(repo, branch, comp_file)
  local dprev = M.preview(repo, branch, demo_file)
  if cprev.error then return nil, cprev.error end
  if dprev.error then return nil, dprev.error end
  local combined = cprev.source .. "\n\n" .. dprev.source
  local ok, compiled = pcall(FileCompiler.compile, combined, demo_file)
  if not ok then
    return "<!doctype html><html><body><pre>" .. str.escape_html(tostring(compiled)) .. "</pre></body></html>", nil
  end
  return "<!doctype html><html><head><meta charset='utf-8'><style>body{font-family:system-ui,sans-serif;padding:18px;margin:0;color:#1e293b}</style></head><body><pre>"
    .. str.escape_html(dprev.source) .. "</pre></body></html>", nil
end

return M
