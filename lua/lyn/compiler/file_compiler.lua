-- Complete .lynl single-file compiler.
-- Compiles .lynl source into executable SSR Lua code + tree-shakeable browser JS + metadata.
local JsxParser = require("lyn.compiler.jsx_parser")
local Analyzer = require("lyn.compiler.analyzer")
local LuaToJs = require("lyn.compiler.lua_to_js")
local Component = require("lyn.compiler.component")
local Flow = require("lyn.compiler.body_flow")
local SourceMap = require("lyn.compiler.source_map")
local CompileError = require("lyn.compiler.compile_error")
local json = require("lyn.util.json")
local str = require("lyn.util.str")

local M = {}

-- A Lua string literal on one line (%q writes a newline as a backslash and a line break, and each line of the
-- compiled Lua is the same line of the .lynl file: errors and the dev error page point at the source)
local function lq(s)
  return (string.format("%q", tostring(s)):gsub("\\\n", "\\n"):gsub("\r", "\\r"))
end
M.lua_quote = lq

-- The compiled lines, each on the line of the .lynl file it came from: the header shares line 1, and when code
-- put in for a JSX element takes more lines than the element (a handler written over several lines), the blank
-- lines the element left behind make up for them. Lua's own errors then name the .lynl line (DC-24, DC-29).
-- Code of an expression in markup says which line it is on (Component.on_line): a line break goes in front of it.
local function aligned_lines(out_lines)
  local final, written = {}, 0 -- (lines so far)
  local function count(text) return select(2, text:gsub("\n", "")) end
  for i, l in ipairs(out_lines) do
    if written < i or not l:match("^%s*$") then
      local parts, at = {}, 1
      written = written + 1
      while true do
        local from, to, line = l:find("\5(%d+)\5", at)
        parts[#parts + 1] = l:sub(at, (from or 0) - 1)
        written = written + count(parts[#parts])
        if not from then break end
        local breaks = math.max(0, tonumber(line) - written)
        parts[#parts + 1] = ("\n"):rep(breaks)
        written, at = written + breaks, to + 1
      end
      final[#final + 1] = table.concat(parts)
    end
  end
  return final
end

local function is_event_attr(name)
  return name:match("^on[A-Z]") ~= nil
end

-- `local name = __Helpers.name` for every helper browser code can call (LuaToJs.BUILTINS) that the header above
-- doesn't declare: what a handler can use, a derived local or markup can use on the server too (DC-03)
local LUA_GLOBALS = { type = true, tostring = true, tonumber = true }
local DECLARED = {
  validate = true, env = true, config = true, db = true, dispatch = true, job_progress = true, is_allowed = true,
  isAllowed = true, z_index = true, z_index_next = true, z_index_current = true, z_index_release = true,
  number_format = true, sprintf = true, urlencode = true, rawurlencode = true, escape_html = true, trim = true,
  split = true, str_contains = true, str_starts_with = true, str_ends_with = true, str_replace = true,
  table_map = true, table_filter = true, table_reduce = true, table_find = true, table_contains = true,
  table_keys = true, table_values = true, table_sum = true, table_slice = true, table_reverse = true,
  table_merge = true, count = true, len = true, json_encode = true, json_decode = true, navigate = true,
}
local helper_locals
local Helpers = require("lyn.runtime.helpers")
function M.browser_helper_locals()
  if helper_locals then return helper_locals end
  local names = {}
  for name in pairs(LuaToJs.BUILTINS) do
    -- error/assert/print are Lua's own: only names the server helpers define get a local
    if not LUA_GLOBALS[name] and not DECLARED[name] and Helpers[name] ~= nil then names[#names + 1] = name end
  end
  table.sort(names)
  local parts = {}
  for _, name in ipairs(names) do parts[#parts + 1] = "local " .. name .. " = __Helpers." .. name .. ";" end
  helper_locals = table.concat(parts, " ")
  return helper_locals
end

-- Compile a single .lynl source string.
-- opts: { path, module_prefix, resolve_server_fn, resolve_component }
function M.compile(src, opts)
  opts = opts or {}
  local path = opts.path or "<inline>.lynl"
  local module_prefix = opts.module_prefix or ""

  -- 1. Extract JSX AST nodes from Lua source
  local template, jsx_nodes = JsxParser.extract(src, path)

  -- 2. Discover all top-level functions & annotations
  local funcs, template_lines = Analyzer.discover_functions(template, src, path)

  local local_fn_names = {}
  local local_comp_names = {}
  local local_comp_ast = {}
  for _, fn in ipairs(funcs) do
    local fqn = module_prefix ~= "" and (module_prefix .. "." .. fn.name) or fn.name
    fn.fqn = fqn
    if fn.is_component then
      local_comp_names[fn.name] = fqn
      local_comp_ast[fn.name] = fn
    else
      local_fn_names[fn.name] = fqn
    end
  end

  local function resolve_server_fn(name)
    if local_fn_names[name] then return local_fn_names[name] end
    if opts.resolve_server_fn then return opts.resolve_server_fn(name) end
    return nil
  end

  local function resolve_component(name)
    if local_comp_names[name] then return local_comp_names[name] end
    if opts.resolve_component then return opts.resolve_component(name) end
    return name
  end

  -- Whether a component is one the app has: true, false, or nil when the compiler can't know (an editor, one file)
  local function known_component(name)
    if local_comp_names[name] then return true end
    if opts.resolve_component then return opts.resolve_component(name) ~= nil end
    return nil
  end

  -- Whether a component of this file has state of its own
  local stateful = {}
  local function is_stateful(fn)
    if stateful[fn] == nil then
      stateful[fn] = false
      local params = {}
      for _, p in ipairs(fn.params) do params[#params + 1] = p.name end
      local ok, flow = pcall(Flow.analyze, {
        body = fn.body, params = params, jsx_nodes = jsx_nodes, raise = error,
        is_server_fn = function(name) return resolve_server_fn(name) ~= nil end,
      })
      stateful[fn] = ok and flow ~= nil and (#flow.states + #flow.contexts + #flow.lives + #flow.calls) > 0
    end
    return stateful[fn]
  end

  local compiled_components = {}
  local compiled_functions = {}
  local server_functions = {}   -- fqn -> true
  local callers = {}            -- fqn -> the components that call it
  local all_permissions = {}
  local all_routes = {}
  local all_services = {}
  local js_blocks = {}
  local debug_js_blocks = {}

  -- Markup in a plain Lua function (a helper that returns HTML) is written once, where it is
  local emit_static_jsx
  local function in_place(code, offset)
    return Component.on_line(offset and (CompileError.line_col(src, offset)),
      Component.with_markup(code, jsx_nodes, src, function(id) return emit_static_jsx(jsx_nodes[id]) end))
  end
  local function value_of(a)
    return a.kind == "bool" and "true" or (a.kind == "string" and lq(a.value)) or "(" .. in_place(a.expr.code, a.expr.offset) .. ")"
  end
  -- (each child is escaped here or is markup already, so the element around it doesn't escape it again)
  local function children_of(node)
    local parts = {}
    for _, c in ipairs(node.children) do
      if c.kind == "text" then parts[#parts + 1] = "__Html.raw(__Html.escape(" .. lq(c.value) .. "))"
      elseif c.kind == "element" then parts[#parts + 1] = emit_static_jsx(c)
      else parts[#parts + 1] = "__Html.raw(__Html.child(" .. in_place(c.code, c.offset) .. "))" end
    end
    return "{" .. table.concat(parts, ", ") .. "}"
  end
  emit_static_jsx = function(node)
    if node.is_fragment then return "__Html.fragment(" .. children_of(node) .. ")" end
    local items, permission = {}, nil
    for _, a in ipairs(node.attrs) do
      if a.name == "permission" then
        permission = value_of(a)
      elseif a.name ~= "key" and (node.is_component or not is_event_attr(a.name)) then
        items[#items + 1] = "[" .. lq(a.name) .. "] = " .. value_of(a)
      end
    end
    local out
    if node.is_component then
      if #node.children > 0 then items[#items + 1] = "children = __Html.fragment(" .. children_of(node) .. ")" end
      out = "__CompReg.render(" .. lq(resolve_component(node.tag)) .. ", {" .. table.concat(items, ", ") .. "})"
    else
      out = "__Html.element(" .. lq(node.tag) .. ", {" .. table.concat(items, ", ") .. "}, " .. children_of(node) .. ")"
    end
    return permission and "(__Perms.allowed(" .. permission .. ") and " .. out .. " or __Html.raw(''))" or out
  end

  -- Build output Lua lines by transforming each function body
  local out_lines = {}
  for idx, l in ipairs(template_lines) do out_lines[idx] = l end

  for _, fn in ipairs(funcs) do
    -- Collect function-level @permission & @service & @route metadata
    for _, perm in ipairs(fn.meta.permissions) do
      all_permissions[#all_permissions + 1] = {
        key = perm.key,
        label = perm.label,
        group = perm.group,
        description = perm.description,
        kind = "component_attr",
        component = fn.fqn,
        file = path,
        line = perm.line,
      }
    end
    if fn.meta.service then
      all_services[fn.fqn] = fn.meta.service
    end
    for _, r in ipairs(fn.meta.routes) do
      all_routes[#all_routes + 1] = {
        kind = fn.is_component and "page" or "endpoint",
        method = fn.is_component and "GET" or r.method,
        path = r.path,
        symbol = fn.fqn,
        name = fn.name,
        params = fn.params,
        meta = fn.meta,
      }
    end

    if not fn.is_component then
      compiled_functions[#compiled_functions + 1] = {
        name = fn.name,
        fqn = fn.fqn,
        params = fn.params,
        line = fn.start_line,
        meta = fn.meta,
      }
      for li = fn.start_line, fn.end_line do
        if out_lines[li]:find("__LYN_JSX_", 1, true) then
          out_lines[li] = in_place(out_lines[li])
        end
      end
    else
      -- COMPONENT COMPILATION
      local analysis = Analyzer.analyze_component(fn, jsx_nodes, src)

      for _, p in ipairs(analysis.permissions) do
        p.file = path
        p.component = fn.fqn
        all_permissions[#all_permissions + 1] = p
      end

      local called = {}
      local compiled = Component.compile({
        fn = fn, jsx_nodes = jsx_nodes, src = src, path = path,
        resolve_server_fn = resolve_server_fn, resolve_component = resolve_component,
        known_component = known_component, is_stateful = is_stateful,
        local_components = local_comp_ast, server_functions = called,
      })
      for fqn in pairs(called) do
        server_functions[fqn] = true
        callers[fqn] = callers[fqn] or {}
        table.insert(callers[fqn], fn.fqn)
      end
      -- (nil: the body isn't Lua. It goes into the compiled file as it is, and loading that names the error's line)
      for bi, l in ipairs(compiled and compiled.lines or {}) do out_lines[fn.start_line + bi] = l end
      local interactive = compiled ~= nil and compiled.interactive

      -- Markup on the line of `function Name(...)` or of its `end` (a component written on one line, DC-11): it
      -- renders on the server; a handler or state there can't be found, so that is an error, never a silent nothing
      for _, li in ipairs({ fn.start_line, fn.end_line }) do
        if compiled and out_lines[li]:find("__LYN_JSX_", 1, true) then
          local function has_events(node)
            if not node or node.kind ~= "element" then return false end
            for _, a in ipairs(node.attrs or {}) do
              if is_event_attr(a.name) and a.kind == "expr" then return true end
              for _, sub in pairs(a.kind == "expr" and a.expr.jsx or {}) do if has_events(sub) then return true end end
            end
            for _, c in ipairs(node.children or {}) do
              if c.kind == "element" and has_events(c) then return true end
              for _, sub in pairs(c.kind == "expr" and c.jsx or {}) do if has_events(sub) then return true end end
            end
            return false
          end
          for sid in out_lines[li]:gmatch("__LYN_JSX_(%d+)__") do
            if interactive or has_events(jsx_nodes[tonumber(sid)]) then
              CompileError.raise("Component " .. fn.name .. " has markup on the same line as `function " .. fn.name
                .. "(...)` or its `end`: put the body on lines of its own", src, fn.start_offset, path)
            end
          end
          out_lines[li] = out_lines[li]:gsub("__LYN_JSX_(%d+)__", compiled.render)
        end
      end

      -- The island's setup goes on the line of `function Name(...)`, after a `;` so a comment there can't swallow
      -- it, and the code after the body on the line of its `end`: lines stay aligned
      if interactive then
        local sig, rest = out_lines[fn.start_line]:match("^(%s*function%s+[%w_]+%s*%b())(.*)$")
        out_lines[fn.start_line] = sig .. " " .. compiled.prologue .. "; " .. rest
        if compiled.tail ~= "" then out_lines[fn.end_line] = compiled.tail .. " " .. out_lines[fn.end_line] end
      end

      -- Build JS registration for interactive component
      local comp_js = ""
      local comp_debug_js = ""
      if interactive then
        -- All of a page's component code goes in one script: lyn.guard() runs each component's on its own, so one
        -- that throws while the script runs is reported with its name and the components after it still register
        local raw_reg = "window.__lyn.guard(" .. json.encode(fn.fqn) .. ",()=>{window.__lyn.register("
          .. json.encode(fn.fqn) .. ",{" .. table.concat(compiled.fields, ",") .. "});});"
        comp_js = SourceMap.minify_js(raw_reg)
        comp_debug_js = SourceMap.inline_debug_js(raw_reg, path, fn.fqn, src, compiled.mappings)
        js_blocks[#js_blocks + 1] = comp_js
        debug_js_blocks[#debug_js_blocks + 1] = comp_debug_js
      end

      compiled_components[#compiled_components + 1] = {
        name = fn.name,
        fqn = fn.fqn,
        params = fn.params,
        interactive = interactive,
        needs = compiled and compiled.needs,
        js = comp_js,
        debug_js = comp_debug_js,
        line = fn.start_line,
        meta = fn.meta,
      }
    end
  end

  -- ... and so is markup outside of these: in a `local function` of the file, or in a table of its own
  for li, line in ipairs(out_lines) do
    if line:find("__LYN_JSX_", 1, true) then out_lines[li] = in_place(line) end
  end

  -- Assemble full executable Lua module
  local header = table.concat({
    "local __Html = require('lyn.runtime.html')",
    "local __CompCtx = require('lyn.runtime.component_context')",
    "local __CompReg = require('lyn.runtime.component_registry')",
    "local __SrvReg = require('lyn.runtime.server_registry')",
    "local __Perms = require('lyn.permissions')",
    "local __Helpers = require('lyn.runtime.helpers')",
    "local Page = require('lyn.runtime.page')",
    "local Db = require('lyn.db.db')",
    "local Auth = require('lyn.auth.auth')",
    "local Live = require('lyn.live.live')",
    "local Queue = require('lyn.queue.queue')",
    "local Mailer = require('lyn.mail.mailer')",
    "local Storage = require('lyn.storage.storage')",
    "local Schedule = require('lyn.schedule.schedule')",
    "local Cache = require('lyn.cache')",
    "local Admin = require('lyn.admin.admin')",
    "local Permissions = __Perms",
    "local validate = __Helpers.validate",
    "local env = __Helpers.env",
    "local config = __Helpers.config",
    "local db = __Helpers.db",
    "local dispatch = __Helpers.dispatch",
    "local job_progress = __Helpers.job_progress",
    "local is_allowed = __Helpers.is_allowed",
    "local isAllowed = __Helpers.is_allowed",
    "local z_index = __Helpers.z_index",
    "local z_index_next = __Helpers.z_index_next",
    "local z_index_current = __Helpers.z_index_current",
    "local z_index_release = __Helpers.z_index_release",
    "local number_format = __Helpers.number_format",
    "local sprintf = __Helpers.sprintf",
    "local urlencode = __Helpers.urlencode",
    "local rawurlencode = __Helpers.rawurlencode",
    "local escape_html = __Helpers.escape_html",
    "local trim = __Helpers.trim",
    "local split = __Helpers.split",
    "local str_contains = __Helpers.str_contains",
    "local str_starts_with = __Helpers.str_starts_with",
    "local str_ends_with = __Helpers.str_ends_with",
    "local str_replace = __Helpers.str_replace",
    "local table_map = __Helpers.table_map",
    "local table_filter = __Helpers.table_filter",
    "local table_reduce = __Helpers.table_reduce",
    "local table_find = __Helpers.table_find",
    "local table_contains = __Helpers.table_contains",
    "local table_keys = __Helpers.table_keys",
    "local table_values = __Helpers.table_values",
    "local table_sum = __Helpers.table_sum",
    "local table_slice = __Helpers.table_slice",
    "local table_reverse = __Helpers.table_reverse",
    "local table_merge = __Helpers.table_merge",
    "local count = __Helpers.count",
    "local len = __Helpers.len",
    "local json_encode = __Helpers.json_encode",
    "local json_decode = __Helpers.json_decode",
    "local RpcError = require('lyn.runtime.rpc_error')",
    "local UploadedFile = require('lyn.http.uploaded_file')",
    "local Response = require('lyn.http.response')",
    "local navigate = __Helpers.navigate",
    "local math = __Helpers.math",
  }, "; ") .. "; " .. M.browser_helper_locals() .. " "

  local footer = { "", "-- Lyn registrations (compiled by Lyn Lua from " .. path .. ")", "local __exports = {}" }
  for _, c in ipairs(compiled_components) do
    local param_names = {}
    for _, p in ipairs(c.params) do param_names[#param_names + 1] = string.format("%q", p.name) end
    if c.interactive then footer[#footer + 1] = "__CompCtx.needs[" .. lq(c.fqn) .. "] = " .. (c.needs or "{}") end
    footer[#footer + 1] = string.format(
      "__CompReg.register(%q, %s, { params = {%s}, interactive = %s, js = %q, debug_js = %q, meta = %s, source = %q, line = %d })",
      c.fqn, c.name, table.concat(param_names, ", "), tostring(c.interactive), c.js, c.debug_js,
      "require('lyn.util.json').decode_strict(" .. string.format("%q", json.encode(c.meta)) .. ")",
      path, c.line
    )
    footer[#footer + 1] = string.format("__exports[%q] = %s", c.name, c.name)
  end
  for _, f in ipairs(compiled_functions) do
    local is_rpc = server_functions[f.fqn] == true
    local meta_json = json.encode({
      params = f.params,
      meta = f.meta,
      source = path,
      line = f.line,
      is_rpc = is_rpc,
    })
    footer[#footer + 1] = string.format(
      "__SrvReg.register_symbol(%q, %s, require('lyn.util.json').decode_strict(%q))",
      f.fqn, f.name, meta_json
    )
    if is_rpc then
      footer[#footer + 1] = string.format("__SrvReg.expose_rpc(%q)", f.fqn)
    end
    footer[#footer + 1] = string.format("__exports[%q] = %s", f.name, f.name)
  end
  footer[#footer + 1] = "return __exports"

  local srv_list = str.keys(server_functions)
  table.sort(srv_list)

  return {
    path = path,
    lua_code = header .. table.concat(aligned_lines(out_lines), "\n") .. "\n" .. table.concat(footer, "\n") .. "\n",
    js_code = table.concat(js_blocks, "\n"),
    debug_js = table.concat(debug_js_blocks, "\n"),
    components = compiled_components,
    functions = compiled_functions,
    routes = all_routes,
    server_functions = srv_list,
    callers = callers,
    permissions = all_permissions,
    services = all_services,
  }
end

return M
