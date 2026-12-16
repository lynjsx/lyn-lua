-- Remote GitHub UI Component Registry (listing, pinned commit preview, demo rendering, and install).
local Outbound = require("lyn.http.outbound")
local FileCompiler = require("lyn.compiler.file_compiler")
local json = require("lyn.util.json")
local fs = require("lyn.util.fs")
local str = require("lyn.util.str")

local M = {}

local DEFAULT_REPO = "lyn-framework/components"
local fetcher = nil
local cache = {}

function M.use_fetcher(fn)
  fetcher = fn
end

function M.clear_cache()
  cache = {}
end

local function valid_repo(repo)
  return type(repo) == "string" and repo:match("^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$") ~= nil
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
  local res = Outbound.get(url, { headers = { ["User-Agent"] = "lyn-lua-registry" } })
  return res
end

function M.list(project, repo, branch, force_refresh)
  repo = (repo and repo ~= "") and repo or DEFAULT_REPO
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

  local dec, err = json.decode(res.body or "{}")
  if err or type(dec) ~= "table" then
    return { error = "Failed to parse registry.json: " .. tostring(err) }
  end

  local comp_dir = project and fs.join(project:source_dir(), "components") or nil
  local items = json.array({})
  local cat_set, tag_set = {}, {}
  for _, c in ipairs(dec.components or {}) do
    local cat = c.category or "General"
    cat_set[cat] = true
    for _, t in ipairs(c.tags or {}) do tag_set[t] = true end
    local fname = fs.basename(c.file or (c.name .. ".lynlua"))
    items[#items + 1] = {
      name = c.name or "Unnamed",
      version = c.version or "1.0.0",
      category = cat,
      description = c.description or "",
      tags = c.tags or json.array({}),
      file = c.file or "",
      demo = c.demo,
      docs = c.docs,
      faq = c.faq,
      author = c.author,
      website = c.website,
      contributedAt = c.contributedAt,
      imageUrl = c.imageUrl,
      installed = comp_dir ~= nil and fs.is_file(fs.join(comp_dir, fname)),
    }
  end

  local categories = json.array(str.keys(cat_set)); table.sort(categories)
  local tags = json.array(str.keys(tag_set)); table.sort(tags)

  local result = {
    repo = repo,
    branch = branch,
    commit = dec.commit or branch,
    empty = #items == 0,
    items = items,
    categories = categories,
    tags = tags,
  }
  cache[ckey] = result
  return result
end

function M.preview(repo, branch, file)
  repo = (repo and repo ~= "") and repo or DEFAULT_REPO
  branch = (branch and branch ~= "") and branch or "main"
  if not valid_repo(repo) or not valid_ref(branch) or not valid_rel_path(file) then
    return { error = "Invalid repository, ref, or file path" }
  end
  local url = "https://raw.githubusercontent.com/" .. repo .. "/" .. branch .. "/" .. file
  local res = fetch_url(url)
  if not res or (res.status or 500) >= 400 then
    return { error = "Could not fetch " .. file .. " from " .. repo }
  end
  local is_md = file:lower():sub(-3) == ".md"
  return {
    file = file,
    kind = is_md and "markdown" or "code",
    source = res.body or "",
  }
end

function M.install(project, opts)
  opts = opts or {}
  local repo = (opts.repo and opts.repo ~= "") and opts.repo or DEFAULT_REPO
  local ref = (opts.commit and opts.commit ~= "") and opts.commit or ((opts.branch and opts.branch ~= "") and opts.branch or "main")
  local file = opts.file or ""
  if not valid_repo(repo) or not valid_ref(ref) or not valid_rel_path(file) then
    return { ok = false, error = "Invalid repository, ref, or file path" }
  end
  local prev = M.preview(repo, ref, file)
  if prev.error then return { ok = false, error = prev.error } end
  local base = fs.basename(file):gsub("%.lyn$", ".lynlua")
  if not base:match("%.lynlua$") then base = base .. ".lynlua" end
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
