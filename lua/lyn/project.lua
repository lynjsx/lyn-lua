-- Lyn Lua Project manager: loads lyn.json, compiles .lynl files with caching,
-- builds RouteTable, discovers permissions/services/admin items, supports check(), freeze(), and clear().
local fs = require("lyn.util.fs")
local json = require("lyn.util.json")
local str = require("lyn.util.str")
local crypto = require("lyn.util.crypto")
local FileCompiler = require("lyn.compiler.file_compiler")
local CompileError = require("lyn.compiler.compile_error")
local RouteTable = require("lyn.routing.route_table")
local ComponentRegistry = require("lyn.runtime.component_registry")
local ServerRegistry = require("lyn.runtime.server_registry")
local Version = require("lyn.version")

local M = {}
M.__index = M

function M.find_config(start_dir)
  local dir = fs.realpath(start_dir or fs.getcwd()) or fs.normalize(start_dir or fs.getcwd())
  while true do
    local candidate = fs.join(dir, "lyn.json")
    if fs.is_file(candidate) then return candidate end
    local parent = fs.dirname(dir)
    if parent == dir or parent == "" then return nil end
    dir = parent
  end
end

function M.from_config(lyn_json_path)
  local cfg_path = lyn_json_path
  if fs.is_dir(cfg_path) then
    cfg_path = fs.join(cfg_path, "lyn.json")
  end
  local raw = assert(fs.read_file(cfg_path), "Cannot read lyn.json at " .. tostring(cfg_path))
  local cfg = json.decode_strict(raw)
  local base_path = fs.realpath(fs.dirname(cfg_path)) or fs.dirname(cfg_path)

  local sources = {}
  if type(cfg.sources) == "table" then
    if str.is_list(cfg.sources) then
      for _, dir in ipairs(cfg.sources) do
        sources[fs.join(base_path, dir)] = dir
      end
    else
      for dir, ns in pairs(cfg.sources) do
        sources[fs.join(base_path, dir)] = ns
      end
    end
  elseif type(cfg.sourceDir) == "string" and cfg.sourceDir ~= "" then
    sources[fs.join(base_path, cfg.sourceDir)] = cfg.sourceDir
  else
    sources[fs.join(base_path, "ui")] = "ui"
  end

  local pages_dir = nil
  if cfg.pages ~= false then
    if type(cfg.pages) == "string" and cfg.pages ~= "" then
      pages_dir = fs.join(base_path, cfg.pages)
    else
      local first_src = next(sources)
      if first_src then
        local p_lower = fs.join(first_src, "pages")
        local p_upper = fs.join(first_src, "Pages")
        pages_dir = fs.is_dir(p_upper) and p_upper or p_lower
      end
    end
  end

  local public_dir = (cfg.public or cfg.publicDir) and fs.join(base_path, cfg.public or cfg.publicDir) or fs.join(base_path, "public")
  local cache_dir = fs.join(base_path, cfg.cache or cfg.cacheDir or ".lyn-cache")
  local bootstrap_file = nil
  if type(cfg.bootstrap) == "string" and cfg.bootstrap ~= "" then
    bootstrap_file = fs.join(base_path, cfg.bootstrap)
  elseif fs.is_file(fs.join(base_path, "bootstrap.lua")) then
    bootstrap_file = fs.join(base_path, "bootstrap.lua")
  end

  return setmetatable({
    root = base_path,
    base_path = base_path,
    config_path = cfg_path,
    config = cfg,
    sources = sources,
    pages_dir = pages_dir,
    public_dir = fs.is_dir(public_dir) and public_dir or nil,
    cache_dir = cache_dir,
    navigation = cfg.navigation or "spa",
    bootstrap_file = bootstrap_file,
    last_compile_info = nil,
    _booted = false,
    _frozen = false,
    _files = {},
    _compiled = {},         -- abs_path -> compiled result
    _mtimes = {},           -- abs_path -> "mtime:size:hash"
    _compiled_to_src = {},  -- compiled_cache_path -> abs_src_path
    _recompiled = {},
    _problems = {},
    _routes = RouteTable.new(),
    _loaded_chunks = {},
  }, M)
end

function M.new(dir)
  local base_path = fs.realpath(dir) or fs.normalize(dir)
  local cfg_path = fs.join(base_path, "lyn.json")
  if fs.is_file(cfg_path) then return M.from_config(cfg_path) end
  local ui_dir = fs.is_dir(fs.join(base_path, "ui")) and fs.join(base_path, "ui") or base_path
  local pages_dir = fs.is_dir(fs.join(ui_dir, "pages")) and fs.join(ui_dir, "pages") or nil
  local public_dir = fs.join(base_path, "public")
  local boot_f = fs.join(base_path, "bootstrap.lua")
  return setmetatable({
    root = base_path,
    base_path = base_path,
    config_path = nil,
    config = {},
    sources = { [ui_dir] = "ui" },
    pages_dir = pages_dir,
    public_dir = fs.is_dir(public_dir) and public_dir or nil,
    cache_dir = fs.join(base_path, ".lyn-cache"),
    navigation = "spa",
    bootstrap_file = fs.is_file(boot_f) and boot_f or nil,
    last_compile_info = nil,
    _booted = false,
    _frozen = false,
    _files = {},
    _compiled = {},
    _mtimes = {},
    _compiled_to_src = {},
    _recompiled = {},
    _problems = {},
    _routes = RouteTable.new(),
    _loaded_chunks = {},
  }, M)
end

function M:base_dir() return self.base_path end
function M:cache_path() return self.cache_dir end
function M:navigation_mode() return self.navigation end
function M:source_dirs() return self.sources end
function M:source_dir() local d = next(self.sources); return d or fs.join(self.base_path, "ui") end
function M:public_path() return self.public_dir end
function M:pages_path() return self.pages_dir end
function M:files() return self._files end
function M:source_files() return self._files end
function M:components()
  local out = {}
  for _, comp in pairs(self._compiled) do
    for _, c in ipairs(comp.components or {}) do
      out[c.fqn or c.name] = c
    end
  end
  return out
end
function M:build()
  local t0 = fs.hrtime_ms()
  self:refresh()
  local dur = math.floor((fs.hrtime_ms() - t0) * 100) / 100
  local count = #self._files
  self.last_compile_info = { compiledFiles = count, durationMs = dur, time = os.date("%H:%M:%S") }
  return { compiled_files = count, duration_ms = dur, problems = self._problems }
end
function M:recompiled() return self._recompiled end
function M:problems() return self._problems end
function M:routes() return self._routes end

function M:display(abs_path)
  return fs.relpath(abs_path, self.base_path)
end

function M:source_of_compiled(compiled_path)
  return self._compiled_to_src[compiled_path]
end

-- The project's .env file: `<root>/.env`, or lyn.json "env" (a path relative to the root, or false for none).
function M:env_file()
  local setting = self.config and self.config.env
  if setting == false then return nil end
  if type(setting) == "string" and setting ~= "" then
    return str.starts_with(setting, "/") and setting or fs.join(self.base_path, setting)
  end
  return fs.join(self.base_path, ".env")
end

-- Loads the project's .env into the environment. Variables that are already set (the real environment of the
-- process, or an earlier Env.load/Env.set) win; the file never overrides them. App.new calls this before it reads
-- any setting, and boot() before bootstrap.lua runs, so APP_KEY, LYN_ENV and the LYN_* options work from .env.
-- Calling it again (or Env.load on the same file in bootstrap.lua) changes nothing.
function M:load_env()
  if self._env_loaded then return self._env_path end
  self._env_loaded = true
  local path = self:env_file()
  if path and fs.is_file(path) then
    require("lyn.config.env").load(path)
    self._env_path = path
  end
  return self._env_path
end

function M:boot()
  if self._booted then return end
  self:load_env()
  self._booted = true
  -- Ensure project root and lua/ are on package.path for bootstrap.lua requires
  local add_paths = {
    self.base_path .. "/?.lua",
    self.base_path .. "/?/init.lua",
    self.base_path .. "/app/?.lua",
  }
  for _, p in ipairs(add_paths) do
    if not package.path:find(p, 1, true) then
      package.path = p .. ";" .. package.path
    end
  end
  if self.bootstrap_file and fs.is_file(self.bootstrap_file) then
    local chunk, err = loadfile(self.bootstrap_file, "t")
    if not chunk then error("Bootstrap syntax error (" .. self.bootstrap_file .. "): " .. tostring(err)) end
    setfenv(chunk, require("lyn.runtime.helpers").script_scope())
    require("lyn.permissions").for_startup(function()
      local ret = chunk(self)
      if type(ret) == "function" then ret(self) end
    end)
  end
end

function M:module_prefix_for(abs_path)
  local rel = self:display(abs_path)
  local no_ext = rel:gsub("%.lynl$", ""):gsub("%.lyn$", "")
  return (no_ext:gsub("[/\\]+", "."))
end

function M:discover_files()
  local found = {}
  local seen = {}
  for src_dir in pairs(self.sources) do
    if fs.is_dir(src_dir) then
      for _, f in ipairs(fs.walk(src_dir, { extensions = { lynl = true } })) do
        if not seen[f] then
          seen[f] = true
          found[#found + 1] = f
        end
      end
    end
  end
  table.sort(found)
  return found
end

function M:compile_file(abs_path, global_fns, global_comps)
  local src = assert(fs.read_file(abs_path), "Cannot read " .. abs_path)
  local prefix = self:module_prefix_for(abs_path)
  local compiled = FileCompiler.compile(src, {
    path = self:display(abs_path),
    module_prefix = prefix,
    resolve_server_fn = function(name) return global_fns and global_fns[name] or nil end,
    resolve_component = function(name) return global_comps and global_comps[name] or nil end,
  })
  -- Write compiled Lua file into .lyn-cache/compiled/
  local compiled_dir = fs.join(self.cache_dir, "compiled")
  fs.mkdir_p(compiled_dir)
  local slug = prefix:gsub("[^A-Za-z0-9_]", "_")
  local hash8 = crypto.sha256(src):sub(1, 10)
  local out_path = fs.join(compiled_dir, slug .. "." .. hash8 .. ".lua")
  fs.write_atomic(out_path, compiled.lua_code)
  compiled.cache_path = out_path
  compiled.abs_path = abs_path
  self._compiled_to_src[out_path] = abs_path
  return compiled
end

-- Convert page file relative path under pages_dir to URL path (e.g. Products/Show.lynl -> /products/show/{param})
local function page_url_for(rel_under_pages, params)
  local no_ext = rel_under_pages:gsub("%.lynl$", "")
  local segs = str.split(no_ext, "/")
  local parts = {}
  for i, seg in ipairs(segs) do
    local slug = str.snake_case(seg):gsub("_", "-")
    if not (i == #segs and slug == "index") then
      parts[#parts + 1] = slug
    end
  end
  -- Append required path params not already in URL
  local url = "/" .. table.concat(parts, "/")
  if url == "/" and #parts == 0 then
    url = "/"
  end
  for _, p in ipairs(params or {}) do
    if not p.optional and not p.has_default and not p.is_request and not p.is_upload then
      if not url:find("{" .. p.name .. "}", 1, true) then
        url = (url == "/" and "" or url) .. "/{" .. p.name .. "}"
      end
    end
  end
  return url
end

-- Middleware for every request of this app (pages, endpoints, server functions, live updates, files in public/),
-- from bootstrap.lua: functions (req, next_fn) or tables with :handle(req, next_fn). The first one is the outermost.
function M:use(...)
  self.middlewares = self.middlewares or {}
  for i = 1, select("#", ...) do
    local mw = select(i, ...)
    if type(mw) ~= "function" and not (type(mw) == "table" and type(mw.handle) == "function") then
      error("project:use: argument " .. i .. " is a " .. type(mw) .. ", not a middleware: give a function(req, next_fn)"
        .. " or a table with :handle(req, next_fn)", 2)
    end
    self.middlewares[#self.middlewares + 1] = mw
  end
  return self
end

function M:rebuild_routes()
  local rt = RouteTable.new()
  local layouts_by_dir = {}
  local middlewares_of = {} -- component fqn -> its @middleware names
  for _, abs in ipairs(self._files) do
    for _, c in ipairs(self._compiled[abs] and self._compiled[abs].components or {}) do
      middlewares_of[c.fqn] = c.meta and c.meta.middlewares
    end
  end
  -- The @middleware names of a stack of layouts, outermost first, each once
  local function layout_middlewares(stack)
    local names = {}
    for _, fqn in ipairs(stack) do
      for _, name in ipairs(middlewares_of[fqn] or {}) do
        if not str.contains_value(names, name) then names[#names + 1] = name end
      end
    end
    return names
  end

  -- Pass 1: find Layout.lynl / layout.lynl and NotFound.lynl / not_found.lynl
  if self.pages_dir and fs.is_dir(self.pages_dir) then
    local pages_real = fs.realpath(self.pages_dir) or self.pages_dir
    for _, abs in ipairs(self._files) do
      local comp = self._compiled[abs]
      if comp then
        local abs_real = fs.realpath(abs) or abs
        if str.starts_with(abs_real, pages_real .. "/") then
          local rel = abs_real:sub(#pages_real + 2)
          local base_low = fs.basename(rel, ".lynl"):lower()
          local dir_key = fs.dirname(rel)
          if dir_key == "." then dir_key = "" end
          if base_low == "layout" and comp.components[1] then
            layouts_by_dir[dir_key] = comp.components[1].fqn
          elseif (base_low == "notfound" or base_low == "not_found") and comp.components[1] then
            local nf_c = comp.components[1]
            local lstack = {}
            if layouts_by_dir[""] then lstack[1] = layouts_by_dir[""] end
            rt:set_not_found({
              path = "/404",
              component = nf_c.fqn,
              layouts = lstack,
              params = nf_c.params,
              meta = nf_c.meta,
              source = comp.path,
            })
          else
            for _, c in ipairs(comp.components) do
              if c.name == "Layout" and not layouts_by_dir[dir_key] then
                layouts_by_dir[dir_key] = c.fqn
              end
            end
          end
        end
      end
    end
  end

  local function collect_layouts(rel_under_pages)
    local stack = {}
    if layouts_by_dir[""] then stack[#stack + 1] = layouts_by_dir[""] end
    local dir = fs.dirname(rel_under_pages)
    if dir ~= "." and dir ~= "" then
      local cur = ""
      for _, seg in ipairs(str.split(dir, "/")) do
        cur = cur == "" and seg or (cur .. "/" .. seg)
        if layouts_by_dir[cur] then
          stack[#stack + 1] = layouts_by_dir[cur]
        end
      end
    end
    return stack
  end

  -- Pass 2: register pages & explicit @route endpoints/pages
  local pages_real = (self.pages_dir and fs.is_dir(self.pages_dir)) and (fs.realpath(self.pages_dir) or self.pages_dir) or nil

  for _, abs in ipairs(self._files) do
    local comp = self._compiled[abs]
    if comp then
      local abs_real = fs.realpath(abs) or abs
      local in_pages = pages_real and str.starts_with(abs_real, pages_real .. "/")
      local rel = in_pages and abs_real:sub(#pages_real + 2) or nil
      local base_low = rel and fs.basename(rel, ".lynl"):lower() or ""

      -- Register explicit @route endpoints
      for _, r in ipairs(comp.routes) do
        if r.kind == "endpoint" then
          rt:add_endpoint({
            method = r.method,
            path = r.path,
            fn = r.symbol,
            params = r.params,
            meta = r.meta,
            source = comp.path,
          })
        end
      end

      -- Register pages (explicit @route on any component first, otherwise file-based default)
      if in_pages and base_low ~= "layout" and base_low ~= "notfound" and base_low ~= "not_found" then
        local layout_stack = collect_layouts(rel)
        local had_explicit = false
        for _, c in ipairs(comp.components) do
          if c.meta and c.meta.routes and #c.meta.routes > 0 then
            had_explicit = true
            for _, r in ipairs(c.meta.routes) do
              rt:add_page({
                path = r.path,
                component = c.fqn,
                layouts = layout_stack,
                params = c.params,
                meta = c.meta,
                source = comp.path,
              })
            end
          end
        end
        if not had_explicit then
          local expected = str.pascal_case(fs.basename(rel, ".lynl")):lower()
          local main_c = nil
          for _, c in ipairs(comp.components) do
            if c.name ~= "Layout" and c.name:lower() == expected then main_c = c; break end
          end
          if not main_c then
            for _, c in ipairs(comp.components) do
              if c.name ~= "Layout" then main_c = c; break end
            end
          end
          if main_c then
            rt:add_page({
              path = page_url_for(rel, main_c.params),
              component = main_c.fqn,
              layouts = layout_stack,
              params = main_c.params,
              meta = main_c.meta,
              source = comp.path,
            })
          end
        end
      else
        -- Components outside pages_dir with explicit @route
        for _, c in ipairs(comp.components) do
          if c.meta and c.meta.routes and #c.meta.routes > 0 then
            for _, r in ipairs(c.meta.routes) do
              rt:add_page({
                path = r.path,
                component = c.fqn,
                layouts = layouts_by_dir[""] and { layouts_by_dir[""] } or {},
                params = c.params,
                meta = c.meta,
                source = comp.path,
              })
            end
          end
        end
      end
    end
  end

  rt:finalize()
  self._routes = rt

  for _, p in ipairs(rt.pages) do p.layout_middlewares = layout_middlewares(p.layouts or {}) end
  if rt.not_found then
    -- Set here: a layout.lynl comes after NotFound.lynl in the file order
    rt.not_found.layouts = layouts_by_dir[""] and { layouts_by_dir[""] } or {}
    rt.not_found.layout_middlewares = layout_middlewares(rt.not_found.layouts)
  end

  -- @rate_limit, @middleware and @csrf apply to a request. On a component that no route leads to (a part of a page,
  -- the 404 page) they would do nothing; a layout's @middleware runs for the pages in it. Neither would @auth on a layout or the 404 page: the pages in a
  -- layout are routes of their own.
  local routed, wrapper, is_layout = {}, {}, {}
  for _, p in ipairs(rt.pages) do routed[p.component] = true end
  for _, fqn in pairs(layouts_by_dir) do wrapper[fqn], is_layout[fqn] = true, true end
  if rt.not_found then wrapper[rt.not_found.component] = true end
  self._wrappers = str.keys(wrapper)
  for _, abs in ipairs(self._files) do
    local comp = self._compiled[abs]
    for _, c in ipairs(comp and comp.components or {}) do
      local m = c.meta or {}
      local tag = (m.rate_limit and "@rate_limit") or (#(m.middlewares or {}) > 0 and not is_layout[c.fqn] and "@middleware") or (m.csrf ~= nil and "@csrf")
        or (m.auth and wrapper[c.fqn] and "@auth")
      if tag and not routed[c.fqn] then
        self._problems[#self._problems + 1] = CompileError.new(tag .. " has no effect on " .. c.name
          .. ", which isn't a page: put it on the page, the endpoint or the server function", comp.path, c.line or 1, 1)
      end
    end
  end
end

-- A guard decides about calls from outside: an endpoint, a call from the browser or another service, the console. On a
-- function that only this app's own Lua code calls it never runs, so it would only look protected.
function M:check_unreachable_guards()
  for _, abs in ipairs(self._files) do
    local comp = self._compiled[abs]
    for _, f in ipairs(comp and comp.functions or {}) do
      local m = f.meta or {}
      local tag = (m.auth and "@auth") or (m.permissions and #m.permissions > 0 and "@permission")
        or (m.rate_limit and "@rate_limit") or (m.middlewares and #m.middlewares > 0 and "@middleware")
      if tag and #(m.routes or {}) == 0 and m.admin == nil and not m.service and not ServerRegistry.is_exposed(f.fqn) then
        self._problems[#self._problems + 1] = CompileError.new(tag .. " has no effect on " .. f.name
          .. "(): only this app's own code calls it, and guards check calls from outside. Put the guard on the page or "
          .. "endpoint that uses it, or check Auth.can()/is_allowed() inside the function", comp.path, f.line or 1, 1)
      end
    end
  end
end

function M:add_problem(message, path, line)
  self._problems[#self._problems + 1] = CompileError.new(message, path, line or 1, 1)
end

-- Functions and components have one name in the whole app: <Counter /> in a third file, or a call of delete_note() in
-- Lua, would reach whichever file was loaded last. (Layouts and the 404 page are found by their file, not their name.)
-- Two routes that answer the same requests are the same kind of mistake.
function M:check_duplicates()
  local wrapper = {}
  for _, fqn in ipairs(self._wrappers or {}) do wrapper[fqn] = true end
  local first = {}
  for _, abs in ipairs(self._files) do
    local comp = self._compiled[abs]
    for _, list in ipairs(comp and { comp.components, comp.functions } or {}) do
      for _, f in ipairs(list) do
        local at = comp.path .. ":" .. (f.line or 1)
        local other = first[f.name]
        if wrapper[f.fqn] then -- not called by its name
        elseif other then
          self:add_problem("Two " .. (f.name:match("^%u") and "components" or "functions") .. " are called " .. f.name
            .. ": " .. other .. " and " .. at .. ". Names are shared by the whole app, so the one loaded last would be used "
            .. "everywhere: rename one, or make it a `local function` if only this file uses it", comp.path, f.line)
        else
          first[f.name] = at
        end
      end
    end
  end

  local lines = {}
  for _, c in pairs(self:components()) do lines[c.fqn] = c.line end
  for fqn, f in pairs(self:functions()) do lines[fqn] = f.line end
  local seen = {}
  local function route(method, r, fqn, what)
    local key = method .. " " .. r.pattern
    local at = r.source .. ":" .. (lines[fqn] or 1)
    if seen[key] then
      self:add_problem(method .. " " .. r.path .. " has two answers: " .. seen[key] .. " and the " .. what .. " at " .. at
        .. ". Only one of them would ever run: give one another path", r.source, lines[fqn])
    else
      seen[key] = "the " .. what .. " at " .. at
    end
  end
  for _, e in ipairs(self._routes.endpoints) do route(e.method, e, e.fn, "endpoint") end
  for _, p in ipairs(self._routes.pages) do route("GET", p, p.component, "page") end
end

-- A Lua error message from a compiled file ("ui/pages/x.lynl:12: msg") as a CompileError at that line of the .lynl
-- file: each line of the compiled Lua is the same line of the source (FileCompiler)
local function lua_error_at(comp, err)
  local msg = tostring(err)
  local p = comp.path:gsub("([%^%$%(%)%%%.%[%]%*%+%-%?])", "%%%1")
  local line, rest = msg:match("^" .. p .. ":(%d+):%s*(.*)$")
  if line then return CompileError.new(rest, comp.path, tonumber(line), 1) end
  return CompileError.new(msg, comp.path, 1, 1)
end
M.lua_error_at = lua_error_at

function M:load_compiled(comp)
  if not comp or not comp.cache_path then return end
  local code = fs.read_file(comp.cache_path) or ""
  -- Named after the .lynl file (and text only: bytecode can crash the VM), so Lua's errors and tracebacks point at
  -- the source, not at the cache
  local chunk, err = load(code, "@" .. comp.path, "t")
  if not chunk then
    error(lua_error_at(comp, err), 0)
  end
  -- Share globals for cross-file component/function calls inside the project
  local exports = require("lyn.permissions").for_startup(chunk)
  if type(exports) == "table" then
    for k, v in pairs(exports) do
      _G[k] = v
    end
  end
  self._loaded_chunks[comp.abs_path] = true
end

function M:refresh(force)
  if self._frozen and not force and #self._files > 0 then
    return self._recompiled
  end

  local files = self:discover_files()
  self._files = files
  self._recompiled = {}

  -- Pre-scan file declarations so cross-file server functions and components resolve cleanly
  local global_fns = {}
  local global_comps = {}
  local need_compile = {}

  -- What each file declares, kept while its mtime and size stay the same (DC-23: reading and hashing every file on
  -- every request was most of a dev-mode request). It is trusted only when it was read at least 2 s after its
  -- mtime: a write in the same second as the read could keep both.
  self._scan = self._scan or {}
  local now = os.time()
  local changed = force or #files ~= #(self._scanned_files or {})
  for _, abs in ipairs(files) do
    local st = fs.stat(abs)
    local stat_sig = st and (tostring(st.mtime) .. ":" .. tostring(st.size)) or "0:0"
    local scan = self._scan[abs]
    if force or not scan or scan.stat_sig ~= stat_sig or not st or scan.read_at - st.mtime < 2 then
      local src = fs.read_file(abs) or ""
      local prefix = scan and scan.prefix or self:module_prefix_for(abs)
      local decls = {}
      for fn_name in src:gmatch("\n?function%s+([A-Za-z_][A-Za-z0-9_]*)%s*%(") do
        decls[#decls + 1] = fn_name
      end
      scan = { stat_sig = stat_sig, read_at = now, prefix = prefix, decls = decls,
        sig = stat_sig .. ":" .. crypto.sha256(src):sub(1, 12) }
      self._scan[abs] = scan
    end
    for _, fn_name in ipairs(scan.decls) do
      local fqn = scan.prefix .. "." .. fn_name
      if fn_name:sub(1, 1):match("[A-Z]") then
        global_comps[fn_name] = fqn
      else
        global_fns[fn_name] = fqn
      end
    end
    if force or self._mtimes[abs] ~= scan.sig or not self._compiled[abs] then
      need_compile[abs] = scan.sig
      changed = true
    end
  end
  for i, abs in ipairs(files) do
    if not changed and (self._scanned_files or {})[i] ~= abs then changed = true end
  end
  self._scanned_files = files
  for abs in pairs(self._scan) do
    if not need_compile[abs] and not self._compiled[abs] then self._scan[abs] = nil end
  end
  -- Nothing new, gone or edited: the routes and server functions are the ones already registered
  if not changed and self._routes_built then
    return self._recompiled -- and so are the problems found then: they stay until a file changes
  end
  self._problems = {}

  -- Remove deleted files from cache
  local current_set = {}
  for _, abs in ipairs(files) do current_set[abs] = true end
  for abs in pairs(self._compiled) do
    if not current_set[abs] then
      self._compiled[abs] = nil
      self._mtimes[abs] = nil
      self._loaded_chunks[abs] = nil
    end
  end

  for _, abs in ipairs(files) do
    if need_compile[abs] then
      local ok, res = pcall(self.compile_file, self, abs, global_fns, global_comps)
      if ok then
        self._compiled[abs] = res
        self._mtimes[abs] = need_compile[abs]
        self._recompiled[#self._recompiled + 1] = abs
        local lok, lerr = pcall(self.load_compiled, self, res)
        if not lok then
          self._compiled[abs] = nil
          self._mtimes[abs] = nil
          self._problems[#self._problems + 1] = CompileError.is_error(lerr) and lerr or lua_error_at(res, lerr)
        end
      else
        local err = CompileError.is_error(res) and res or CompileError.new(tostring(res), self:display(abs), 1, 1)
        self._problems[#self._problems + 1] = err
      end
    elseif self._compiled[abs] and not self._loaded_chunks[abs] then
      local lok, lerr = pcall(self.load_compiled, self, self._compiled[abs])
      if not lok then
        self._problems[#self._problems + 1] = CompileError.is_error(lerr) and lerr or lua_error_at(self._compiled[abs], lerr)
      end
    end
  end

  -- Expose all cross-file server functions referenced by any compiled component
  for _, comp in pairs(self._compiled) do
    for _, sf in ipairs(comp.server_functions or {}) do
      ServerRegistry.expose_rpc(sf)
    end
  end

  self:rebuild_routes()
  self:check_unreachable_guards()
  self:check_duplicates()
  self._routes_built = true
  return self._recompiled
end

function M:check()
  self:refresh(true)
  local problems = {}
  for _, p in ipairs(self._problems) do problems[#problems + 1] = p end
  -- Check Lua syntax of compiled files as an additional safeguard
  for _, abs in ipairs(self._files) do
    local c = self._compiled[abs]
    if c and c.lua_code then
      local fn, err = load(c.lua_code, "@" .. c.path, "t")
      if not fn then
        problems[#problems + 1] = lua_error_at(c, err)
      end
    end
  end
  return problems
end

function M:freeze()
  local problems = self:check()
  if #problems > 0 then return problems end
  self._frozen = true
  fs.mkdir_p(self.cache_dir)
  local manifest = {
    version = Version.VERSION,
    frozen = true,
    files = {},
  }
  for _, abs in ipairs(self._files) do
    local c = self._compiled[abs]
    manifest.files[self:display(abs)] = c and c.cache_path or ""
  end
  fs.write_atomic(fs.join(self.cache_dir, "manifest.json"), json.encode(manifest, { pretty = true }))
  return {}
end

function M:clear()
  self._frozen = false
  self._compiled = {}
  self._mtimes = {}
  self._scan = {}
  self._routes_built = false
  self._loaded_chunks = {}
  fs.rm_rf(self.cache_dir)
end

function M:components()
  local out = {}
  for _, abs in ipairs(self._files) do
    local c = self._compiled[abs]
    if c then
      for _, comp in ipairs(c.components) do
        out[comp.fqn] = comp
      end
    end
  end
  return out
end

function M:functions()
  local out = {}
  for _, abs in ipairs(self._files) do
    local c = self._compiled[abs]
    if c then
      for _, fn in ipairs(c.functions) do
        out[fn.fqn] = {
          name = fn.name,
          fqn = fn.fqn,
          params = fn.params,
          path = c.path,
          line = fn.line,
          meta = fn.meta,
        }
      end
    end
  end
  return out
end

function M:server_functions()
  local out = {}
  local all_fns = self:functions()
  for _, abs in ipairs(self._files) do
    local c = self._compiled[abs]
    if c then
      for _, fqn in ipairs(c.server_functions) do
        local info = all_fns[fqn] or { fqn = fqn, path = c.path, line = 0, params = {}, meta = {} }
        out[fqn] = info
      end
    end
  end
  return out
end

-- The component graph Lyn Studio draws: components, props, what renders what, pages, layouts and contexts
-- (lyn.dev.graph). Call refresh() first for the current routes.
function M:graph()
  return require("lyn.dev.graph").build(self)
end

function M:permissions()
  local out = {}
  for _, abs in ipairs(self._files) do
    local c = self._compiled[abs]
    if c then
      for _, p in ipairs(c.permissions) do
        out[#out + 1] = p
      end
    end
  end
  return out
end

function M:services()
  local out = {}
  for _, abs in ipairs(self._files) do
    local c = self._compiled[abs]
    if c then
      for fqn, svc in pairs(c.services) do
        out[svc] = out[svc] or {}
        out[svc][#out[svc] + 1] = fqn
      end
    end
  end
  for _, list in pairs(out) do table.sort(list) end
  return out
end

return M
