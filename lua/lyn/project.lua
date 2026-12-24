-- Lyn Lua Project manager: loads lyn.json, compiles .lynl files with caching,
-- builds RouteTable, discovers permissions/services/admin items, supports check(), freeze(), and clear().
local fs = require("lyn.util.fs")
local json = require("lyn.util.json")
local str = require("lyn.util.str")
local crypto = require("lyn.util.crypto")
local CacheFolder = require("lyn.cache_folder")
local FileCompiler = require("lyn.compiler.file_compiler")
local CompileError = require("lyn.compiler.compile_error")
local SourceFile = require("lyn.compiler.source_file")
local RouteTable = require("lyn.routing.route_table")
local ComponentRegistry = require("lyn.runtime.component_registry")
local ServerRegistry = require("lyn.runtime.server_registry")
local ProjectConfig = require("lyn.config.project_config")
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

local function open_project(base_path, cfg_path)
  local c = ProjectConfig.resolve(base_path, cfg_path)
  local sources = {} -- abs folder -> its path from the root
  for _, dir in ipairs(c.sources) do sources[dir] = fs.relpath(dir, base_path) end
  return setmetatable({
    root = base_path,
    base_path = base_path,
    config_path = cfg_path,
    config = c.values,
    config_problems = c.problems, -- wrong keys of lyn.json: `lynlua check` fails, the app runs with the defaults
    name = c.name,
    port = c.port,
    sources = sources,
    source_list = c.sources,
    pages_dir = c.pages,
    components_dir = c.components,
    public_dir = c.public,
    cache_dir = c.cache,
    database_file = c.database,
    migrations_dir = c.migrations,
    navigation = c.navigation,
    extension = c.extension, -- of the files the generators write, without the dot
    bootstrap_file = c.bootstrap,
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

function M.from_config(lyn_json_path)
  local cfg_path = lyn_json_path
  if fs.is_dir(cfg_path) then
    cfg_path = fs.join(cfg_path, "lyn.json")
  end
  return open_project(fs.realpath(fs.dirname(cfg_path)) or fs.dirname(cfg_path), cfg_path)
end

-- The project in a folder; without a lyn.json, with the defaults
function M.new(dir)
  local base_path = fs.realpath(dir) or fs.normalize(dir)
  local cfg_path = fs.join(base_path, "lyn.json")
  return open_project(base_path, fs.is_file(cfg_path) and cfg_path or nil)
end

function M:base_dir() return self.base_path end
function M:cache_path() return self.cache_dir end
function M:navigation_mode() return self.navigation end
function M:source_dirs() return self.sources end
function M:source_dir() return self.source_list[1] or fs.join(self.base_path, "ui") end
function M:public_path() return self.public_dir end
function M:pages_path() return self.pages_dir end
function M:files() return self._files end
function M:source_files() return self._files end
function M:build()
  local t0 = fs.hrtime_ms()
  self:refresh()
  local dur = math.floor((fs.hrtime_ms() - t0) * 100) / 100
  return { compiled_files = #self._files, duration_ms = dur, problems = self:all_problems() }
end
function M:recompiled() return self._recompiled end
function M:problems() return self._problems end

-- problems(), and the wrong keys of lyn.json: the app runs without those, but `lynlua check` and a build don't pass
function M:all_problems()
  local out = {}
  for _, list in ipairs({ self.config_problems, self._problems }) do
    for _, p in ipairs(list) do out[#out + 1] = p end
  end
  return out
end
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
-- any setting, and boot() before app/boot.lua runs, so APP_KEY, LYN_ENV and the LYN_* options work from .env.
-- Calling it again (or Env.load on the same file in app/boot.lua) changes nothing.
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

-- The app's own modules: require("app.models.post"), or require("models.post") for one in app/
function M:add_module_paths()
  for _, p in ipairs({ self.base_path .. "/?.lua", self.base_path .. "/?/init.lua", self.base_path .. "/app/?.lua" }) do
    if not package.path:find(p, 1, true) then package.path = p .. ";" .. package.path end
  end
end

-- fn(), whose errors name the line of the bootstrap file that led to them: "app/boot.lua:7: file is not a database"
local function naming_line(shown, fn)
  local pattern = fs.basename(shown):gsub("%p", "%%%0") .. ":(%d+): "
  local ok, res = xpcall(fn, function(e)
    local message = type(e) == "table" and e.message or e
    if type(message) ~= "string" then return e end
    local line = message:match("^[^\n:]*" .. pattern)
    if line then
      message = message:gsub("^[^\n:]*" .. pattern, "") -- (Lua shortens a long path in front)
    else
      line = debug.traceback("", 2):match(pattern .. "in ")
      message = message:gsub("^[^\n:]*lua/lyn/[%w_/]+%.lua:%d+: ", "") -- a place in Lyn's own files says nothing
    end
    if line then message = shown .. ":" .. line .. ": " .. message end
    if type(e) ~= "table" then return message end
    e.message = message
    return e
  end)
  if not ok then error(res, 0) end
end

function M:boot()
  if self._booted then return end
  self:load_env()
  self._booted = true
  self:add_module_paths()
  if self.bootstrap_file and fs.is_file(self.bootstrap_file) then
    local chunk, err = loadfile(self.bootstrap_file, "t")
    if not chunk then error("Bootstrap syntax error (" .. self:display(self.bootstrap_file) .. "): " .. tostring(err), 0) end
    setfenv(chunk, require("lyn.runtime.helpers").script_scope())
    require("lyn.permissions").for_startup(function()
      naming_line(self:display(self.bootstrap_file), function()
        local ret = chunk(self)
        if type(ret) == "function" then ret(self) end
      end)
    end)
  end
  -- lyn.json's "database", when the bootstrap connected none: opened (and created) by the first query
  local Db = require("lyn.db.db")
  if self.database_file and not Db.has_connection() then
    Db.register("sqlite:" .. self.database_file, { wal = true })
  end
end

function M:module_prefix_for(abs_path)
  return (SourceFile.without_extension(self:display(abs_path)):gsub("[/\\]+", "."))
end

function M:discover_files()
  local found = {}
  local seen = {}
  for src_dir in pairs(self.sources) do
    if fs.is_dir(src_dir) then
      for _, f in ipairs(fs.walk(src_dir, { extensions = SourceFile.SET })) do
        if not seen[f] and SourceFile.is(f) then
          seen[f] = true
          found[#found + 1] = f
        end
      end
    end
  end
  table.sort(found)
  return found
end

-- names: { functions, components } of the whole app, name -> fqn
local function compile_with(self, abs_path, src, names)
  return FileCompiler.compile(src, {
    path = self:display(abs_path),
    module_prefix = self:module_prefix_for(abs_path),
    resolve_server_fn = function(name) return names.functions[name] end,
    resolve_component = function(name) return names.components[name] end,
  })
end

function M:compile_file(abs_path, names)
  names = names or { functions = {}, components = {} }
  local src = assert(fs.read_file(abs_path), "Cannot read " .. abs_path)
  local prefix = self:module_prefix_for(abs_path)
  local compiled = compile_with(self, abs_path, src, names)
  -- Write compiled Lua file into .lyn-cache/compiled/
  local compiled_dir = fs.join(self.cache_dir, "compiled")
  fs.mkdir_p(compiled_dir)
  local slug = prefix:gsub("[^A-Za-z0-9_]", "_")
  -- (Card.lynl and Card.llua: two files, also while one is renamed to the other)
  if SourceFile.extension(abs_path) ~= SourceFile.EXTENSIONS[1] then slug = slug .. "." .. (SourceFile.extension(abs_path) or "lua") end
  local hash8 = crypto.sha256(src):sub(1, 10)
  local out_path = fs.join(compiled_dir, slug .. "." .. hash8 .. ".lua")
  fs.write_atomic(out_path, compiled.lua_code)
  compiled.cache_path = out_path
  compiled.abs_path = abs_path
  self._compiled_to_src[out_path] = abs_path
  return compiled
end

-- Compiles `source` as the file `abs_path` of this project would be, without writing anything: it may use the app's
-- other components and functions. Raises a CompileError when it doesn't compile here, or has a name another file has.
-- Call refresh() first.
function M:compile_source(abs_path, source)
  local names, where = { functions = {}, components = {} }, {}
  local own = self:display(abs_path)
  for _, c in pairs(self._compiled) do
    if c.path ~= own then
      for _, f in ipairs(c.functions) do names.functions[f.name], where[f.name] = f.fqn, c.path end
      for _, f in ipairs(c.components) do names.components[f.name], where[f.name] = f.fqn, c.path end
    end
  end
  for _, fqn in ipairs(self._wrappers or {}) do where[fqn:match("[^%.]+$")] = nil end -- (found by file, not by name)
  local compiled = compile_with(self, abs_path, source, names)
  for _, list in ipairs({ compiled.components, compiled.functions }) do
    for _, f in ipairs(list) do
      if where[f.name] then
        error(CompileError.new("This app already has a " .. (f.name:find("^%u") and "component" or "function")
          .. " called " .. f.name .. ", in " .. where[f.name] .. ": names are shared by the whole app", own, f.line or 1, 1), 0)
      end
    end
  end
  return compiled
end

-- Adds a source file to the project, or replaces one with opts.overwrite. A file the app can't be built with (see
-- compile_source; or a page at a URL that is taken) isn't kept. Never writes through a symbolic link: that would change
-- a file somewhere else. opts.what is what messages call it.
function M:add_file(path, source, opts)
  opts = opts or {}
  local what = opts.what or "File"
  self:refresh()
  if fs.is_symlink(path) then error(path .. " is a symbolic link; not writing through it", 0) end
  local before = fs.is_file(path) and fs.read_file(path) or nil
  if before and not opts.overwrite then
    error(what .. " already exists: " .. path .. " (pass --force to overwrite)", 0)
  end
  self:compile_source(path, source)
  local known = {}
  for _, p in ipairs(self._problems) do known[tostring(p)] = true end

  if not fs.mkdir_p(fs.dirname(path)) then error("Cannot create " .. fs.dirname(path), 0) end
  local ok
  if before then ok = fs.write_atomic(path, source) else ok = fs.write_new_file(path, source) end
  if not ok then
    -- (of two at the same time, one creates it)
    if not before and fs.lstat(path) then error(what .. " already exists: " .. path .. " (pass --force to overwrite)", 0) end
    error("Cannot write " .. path, 0)
  end
  self:refresh()
  for _, p in ipairs(self._problems) do
    if not known[tostring(p)] then
      if before then fs.write_atomic(path, before) else fs.remove(path) end
      self:refresh()
      error("The " .. what:lower():match("%a+$") .. " would not work here, so it was not kept: " .. tostring(p), 0)
    end
  end
end

-- Convert page file relative path under pages_dir to URL path (e.g. Products/Show.lynl -> /products/show/{param})
local function page_url_for(rel_under_pages, params)
  local segs = str.split(SourceFile.without_extension(rel_under_pages), "/")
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
-- from app/boot.lua: functions (req, next_fn) or tables with :handle(req, next_fn). The first one is the outermost.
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
    local only = {} -- "layouts <folder>" -> the file
    for _, abs in ipairs(self._files) do
      local comp = self._compiled[abs]
      if comp then
        local abs_real = fs.realpath(abs) or abs
        if str.starts_with(abs_real, pages_real .. "/") then
          local rel = abs_real:sub(#pages_real + 2)
          local base_low = SourceFile.name(rel):lower()
          local dir_key = fs.dirname(rel)
          if dir_key == "." then dir_key = "" end
          -- A folder has one layout and one 404 page: which of two files counted would be a matter of their names
          local kind = base_low == "layout" and "layouts" or (base_low == "notfound" or base_low == "not_found") and "404 pages"
          local place = kind and kind .. " " .. dir_key
          if place and only[place] then
            self:add_problem("Two " .. kind .. " are in " .. fs.dirname(comp.path) .. ": " .. only[place] .. " and " .. comp.path
              .. ". A folder has one: remove the other", comp.path)
          elseif place then
            only[place] = comp.path
          end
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
      local base_low = rel and SourceFile.name(rel):lower() or ""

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
          local expected = str.pascal_case(SourceFile.name(rel)):lower()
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
  local code = fs.read_file(comp.cache_path) or comp.lua_code -- (a cache folder that can't be written to)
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

  self:add_module_paths() -- (`check` and `build` compile without running the bootstrap)
  local t0 = fs.hrtime_ms()
  local files = self:discover_files()
  self._files = files
  self._recompiled = {}

  -- Pre-scan file declarations so cross-file server functions and components resolve cleanly
  local names = { functions = {}, components = {} }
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
        names.components[fn_name] = fqn
      else
        names.functions[fn_name] = fqn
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
  for abs, compiled in pairs(self._compiled) do
    if not current_set[abs] then
      fs.remove(compiled.cache_path)
      self._compiled_to_src[compiled.cache_path] = nil
      self._compiled[abs] = nil
      self._mtimes[abs] = nil
      self._loaded_chunks[abs] = nil
    end
  end

  for _, abs in ipairs(files) do
    if need_compile[abs] then
      local ok, res = pcall(self.compile_file, self, abs, names)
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
  if #self._recompiled > 0 or not self.last_compile_info then
    self.last_compile_info = {
      durationMs = math.floor((fs.hrtime_ms() - t0) * 100) / 100,
      compiledFiles = #self._recompiled,
      totalFiles = #files,
      time = os.date("%H:%M:%S"),
      timestamp = os.time(),
    }
  end
  return self._recompiled
end

function M:check()
  self:refresh(true)
  local problems = self:all_problems()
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

-- Whether an earlier freeze() wrote this file. A web app can have a manifest.json of its own.
local function is_frozen_manifest(path)
  local data = not fs.is_symlink(path) and fs.is_file(path) and json.decode(fs.read_file(path) or "")
  return type(data) == "table" and data.frozen == true and type(data.version) == "string" and type(data.files) == "table"
end

function M:freeze()
  local problems = self:check()
  if #problems > 0 then return problems end
  local manifest_path = fs.join(self.cache_dir, "manifest.json")
  if fs.lstat(manifest_path) and not is_frozen_manifest(manifest_path) then
    return { self:display(manifest_path) .. " isn't Lyn's, and a frozen app writes its list of compiled files there: give"
      .. ' "cache" in lyn.json a folder of its own, such as ".lyn-cache"' }
  end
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
  fs.write_atomic(manifest_path, json.encode(manifest, { pretty = true }))
  return {}
end

-- Whether the source files are looked at no more
function M:is_frozen() return self._frozen end

-- What `lynlua clear` does. Raises (a text), with nothing deleted, when the cache folder holds something of the app; also
-- when something in it can't be deleted.
function M:clear()
  CacheFolder.clear(self)
  self._frozen = false
  self._compiled = {}
  self._mtimes = {}
  self._scan = {}
  self._routes_built = false
  self._loaded_chunks = {}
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
        local info = out[fqn] or all_fns[fqn] or { fqn = fqn, path = c.path, line = 0, params = {}, meta = {} }
        info.callers = info.callers or {}
        for _, caller in ipairs(c.callers[fqn] or {}) do info.callers[#info.callers + 1] = caller end
        out[fqn] = info
      end
    end
  end
  for _, info in pairs(out) do table.sort(info.callers) end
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
