-- The component graph Lyn Studio draws (GET /_lyn/studio/api/graph): every component of the project with its props,
-- the components it renders (and the props it passes them), the pages and layouts, and the contexts each component
-- reads or writes: shared browser state (`local cart = context("cart", {})`) and request values on the server
-- (`Context.get("workspace")`, `Context.set/define(...)`).
--
-- Built from the compiler's own parse of each .lynl file: the JSX parser's nodes, the analyzer's functions and
-- @param annotations, and the body analysis the compiler uses for state (which context() variables a handler
-- assigns). A file that doesn't parse is listed in `problems` and the rest is still drawn. The shape is the same in
-- every Lyn port; the view is studio-graph.js.
local fs = require("lyn.util.fs")
local json = require("lyn.util.json")
local JsxParser = require("lyn.compiler.jsx_parser")
local Analyzer = require("lyn.compiler.analyzer")
local Flow = require("lyn.compiler.body_flow")
local CompileError = require("lyn.compiler.compile_error")

local M = {}

-- The props of a component: its parameters, with the type and default of their `-- @param name type = default`
local function graph_props(fn)
  local hints = fn.meta and fn.meta.param_hints or {}
  local out = json.array({})
  for _, p in ipairs(fn.params) do
    local hint = hints[p.name]
    out[#out + 1] = {
      name = p.name,
      type = hint and ((hint.nullable and "?" or "") .. (hint.type or "")) or "",
      -- Lua passes nil for a prop left out: only one annotated with a type that isn't ?nullable and has no default
      -- is one the component needs
      required = hint ~= nil and not hint.optional,
      default = hint and hint.default_text or json.null,
    }
  end
  return out
end

-- [key, "read"|"write"] for each Context.get/has/set/define("key", ...) in some Lua code
local function server_context_uses(code)
  local out, seen = {}, {}
  for method, key in code:gmatch("Context%s*[%.:]%s*([%a_]+)%s*%(%s*[\"']([^\"'\n]+)[\"']") do
    local access = (method == "get" or method == "has") and "read"
      or ((method == "set" or method == "define") and "write") or nil
    if access and not seen[key .. "|" .. access] then
      seen[key .. "|" .. access] = true
      out[#out + 1] = { key, access }
    end
  end
  return out
end

-- Calls visit(node) for every component tag in a JSX tree, nested ones (in attribute values and {...}) included
local function component_tags(node, visit, seen)
  if type(node) ~= "table" or node.kind ~= "element" or seen[node] then return end
  seen[node] = true
  if node.is_component then visit(node) end
  local function nested(jsx)
    local list = {}
    for _, sub in pairs(jsx or {}) do list[#list + 1] = sub end
    table.sort(list, function(a, b) return (a.start_offset or 0) < (b.start_offset or 0) end)
    for _, sub in ipairs(list) do component_tags(sub, visit, seen) end
  end
  for _, a in ipairs(node.attrs or {}) do
    if a.kind == "expr" and a.expr then nested(a.expr.jsx) end
  end
  for _, c in ipairs(node.children or {}) do
    if c.kind == "element" then component_tags(c, visit, seen)
    elseif c.kind == "expr" then nested(c.jsx) end
  end
end

local function problem_of(err, file)
  if CompileError.is_error(err) then
    return { file = file, line = err.source_line or 0, message = err.message }
  end
  return { file = file, line = 0, message = tostring(err) }
end

function M.build(project)
  local rt = project:routes()
  local pages, layouts_of, layouts = {}, {}, {}
  for _, p in ipairs(rt.pages or {}) do
    if pages[p.component] == nil then
      pages[p.component] = p.path
      layouts_of[p.component] = p.layouts or {}
    end
    for _, l in ipairs(p.layouts or {}) do layouts[l] = true end
  end
  if rt.not_found then
    -- The page for paths nothing else answers
    if pages[rt.not_found.component] == nil then
      pages[rt.not_found.component] = "/*"
      layouts_of[rt.not_found.component] = rt.not_found.layouts or {}
    end
    for _, l in ipairs(rt.not_found.layouts or {}) do layouts[l] = true end
  end

  -- 1. Parse every file as the compiler does
  local parsed, problems = {}, json.array({})
  local by_name, fns_by_name = {}, {}
  for _, abs in ipairs(project:discover_files()) do
    local file = project:display(abs)
    local src = fs.read_file(abs)
    if not src then
      problems[#problems + 1] = { file = file, line = 0, message = "Cannot read " .. file }
    else
      local ok, res = pcall(function()
        local template, jsx_nodes = JsxParser.extract(src, file)
        local funcs = Analyzer.discover_functions(template, src, file)
        return { abs = abs, file = file, src = src, jsx_nodes = jsx_nodes, funcs = funcs,
          prefix = project:module_prefix_for(abs) }
      end)
      if ok then
        parsed[#parsed + 1] = res
        -- Components and functions have one name in the whole app (Project:refresh): the last file loaded wins
        for _, fn in ipairs(res.funcs) do
          fn.fqn = res.prefix ~= "" and (res.prefix .. "." .. fn.name) or fn.name
          if fn.is_component then by_name[fn.name] = fn.fqn else fns_by_name[fn.name] = fn.fqn end
        end
      else
        problems[#problems + 1] = problem_of(res, file)
      end
    end
  end

  local contexts = {}
  local function use_context(kind, key, who, access, default)
    local id = kind .. ":" .. key
    local ctx = contexts[id]
    if not ctx then
      ctx = { id = id, key = key, kind = kind, default = json.null, readers = json.array({}), writers = json.array({}) }
      contexts[id] = ctx
    end
    if default ~= nil and ctx.default == json.null then ctx.default = default end
    local list = access == "write" and ctx.writers or ctx.readers
    for _, w in ipairs(list) do if w == who then return end end
    list[#list + 1] = who
  end

  -- 2. Each component: props, what it renders, its contexts
  local components = {}
  for _, f in ipairs(parsed) do
    local local_names = {}
    for _, fn in ipairs(f.funcs) do
      if fn.is_component then local_names[fn.name] = fn.fqn end
    end
    for _, fn in ipairs(f.funcs) do
      -- Request values on the server: any function can read or set them
      for _, use in ipairs(server_context_uses(fn.body)) do use_context("server", use[1], fn.fqn, use[2]) end

      if fn.is_component then
        local tags = {}
        local seen = {}
        for id in fn.body:gmatch("__LYN_JSX_(%d+)__") do
          component_tags(f.jsx_nodes[tonumber(id)], function(tag) tags[#tags + 1] = tag end, seen)
        end
        table.sort(tags, function(a, b) return (a.start_offset or 0) < (b.start_offset or 0) end)
        local renders = json.array({})
        for _, tag in ipairs(tags) do
          local props, has = json.array({}), {}
          for _, a in ipairs(tag.attrs or {}) do
            -- key and permission are read by Lyn, not passed to the component
            if a.name ~= "key" and a.name ~= "permission" and not has[a.name] then
              has[a.name] = true
              props[#props + 1] = a.name
            end
          end
          if #(tag.children or {}) > 0 and not has.children then props[#props + 1] = "children" end
          renders[#renders + 1] = {
            component = local_names[tag.tag] or by_name[tag.tag] or json.null,
            tag = tag.tag,
            props = props,
            line = (CompileError.line_col(f.src, tag.start_offset)),
          }
        end

        -- context(): the same analysis that makes the component's state; a handler assigning the variable writes it
        local uses = json.array({})
        local names = {}
        for _, p in ipairs(fn.params) do names[#names + 1] = p.name end
        local ok, flow = pcall(Flow.analyze, {
          body = fn.body, params = names, jsx_nodes = f.jsx_nodes,
          raise = function(msg, pos)
            local line = CompileError.line_col(fn.body, pos or 1)
            error(CompileError.new(msg, f.file, fn.start_line + line, 1), 0)
          end,
          is_server_fn = function(name) return fns_by_name[name] ~= nil end,
        })
        if not ok then
          problems[#problems + 1] = problem_of(flow, f.file)
        else
          for _, c in ipairs(flow and flow.contexts or {}) do
            local access = c.var and c.var.mutated and "write" or "read"
            use_context("client", c.key, fn.fqn, "read", c.default)
            if access == "write" then use_context("client", c.key, fn.fqn, "write") end
            uses[#uses + 1] = { id = "client:" .. c.key, key = c.key, kind = "client", access = access, variable = c.name }
          end
        end
        for _, use in ipairs(server_context_uses(fn.body)) do
          uses[#uses + 1] = { id = "server:" .. use[1], key = use[1], kind = "server", access = use[2] }
        end

        components[#components + 1] = {
          id = fn.fqn,
          name = fn.name,
          file = f.file,
          line = fn.start_line,
          kind = pages[fn.fqn] and "page" or (layouts[fn.fqn] and "layout" or "component"),
          route = pages[fn.fqn] or json.null,
          layouts = json.array({ unpack(layouts_of[fn.fqn] or {}) }),
          props = graph_props(fn),
          renders = renders,
          contexts = uses,
        }
      end
    end
  end

  -- What bootstrap.lua defines or sets for every request
  local boot = project.bootstrap_file
  if boot and fs.is_file(boot) then
    for _, use in ipairs(server_context_uses(fs.read_file(boot) or "")) do
      use_context("server", use[1], project:display(boot), use[2])
    end
  end

  table.sort(components, function(a, b)
    if a.file ~= b.file then return a.file < b.file end
    return a.line < b.line
  end)
  local ids = {}
  for id in pairs(contexts) do ids[#ids + 1] = id end
  table.sort(ids)
  local list = json.array({})
  for _, id in ipairs(ids) do list[#list + 1] = contexts[id] end
  return { components = json.array(components), contexts = list, problems = problems }
end

return M
