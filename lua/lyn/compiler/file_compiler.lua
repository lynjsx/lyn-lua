-- Complete .lynl single-file compiler.
-- Compiles .lynl source into executable SSR Lua code + tree-shakeable browser JS + metadata.
local JsxParser = require("lyn.compiler.jsx_parser")
local Analyzer = require("lyn.compiler.analyzer")
local LuaToJs = require("lyn.compiler.lua_to_js")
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
local function aligned_lines(out_lines)
  local final = {}
  local carry = 0
  for _, l in ipairs(out_lines) do
    if carry > 0 and l:match("^%s*$") then
      carry = carry - 1
    else
      final[#final + 1] = l
      local _, k = l:gsub("\n", "")
      carry = k
    end
  end
  return final
end

local EVENT_ALIASES = {
  doubleclick = "dblclick",
}

local function dom_event_name(attr_name)
  local ev = attr_name:sub(3):lower()
  return EVENT_ALIASES[ev] or ev
end

-- An element attribute's browser value, as lyn.runtime.html.attribute() writes it on the server: Lua truthiness
-- for boolean attributes, numbers as tostring() writes them, class/style tables (see lua_attr in runtime/lua.js).
-- key (the list key) and html (trusted markup) keep their value.
local function lua_attr_js(name, js)
  if name == "key" or name == "html" then return js end
  return "__pe.php.lua_attr(" .. json.encode(name) .. "," .. js .. ")"
end

local function is_event_attr(name)
  return name:match("^on[A-Z]") ~= nil
end

local function expr_depends_on_reactive(code, analysis)
  if not analysis.interactive then return false end
  if code:find("Page%.path%s*%(%s*%)") then return true end
  for ident in code:gmatch("%f[%w_]([A-Za-z_][A-Za-z0-9_]*)%f[^%w_]") do
    if analysis.state_map[ident] or analysis.derived[ident] or analysis.call_run_map[ident] ~= nil then
      return true
    end
  end
  return false
end

local function expr_contains_jsx(code, expr_node)
  if expr_node and expr_node.jsx and next(expr_node.jsx) ~= nil then
    return true
  end
  return code:find("__LYN_JSX_", 1, true) ~= nil
end

-- Check if expression might produce markup (nested JSX, array_map/table_map, component call, children)
local function is_block_expr(expr_node, analysis)
  local code = expr_node.code or ""
  if expr_contains_jsx(code, expr_node) then return true end
  if code:find("table_map", 1, true) or code:find("array_map", 1, true) then return true end
  if code == "children" then return true end
  return false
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

  -- The line of src at a byte offset (JSX expressions know theirs): what compile errors in their code name
  local function line_at(offset)
    if not offset then return nil end
    return (CompileError.line_col(src, offset))
  end
  local function expr_line(a)
    return line_at((a.expr and a.expr.offset) or a.offset)
  end

  local compiled_components = {}
  local compiled_functions = {}
  local server_functions = {}   -- fqn -> true
  local all_permissions = {}
  local all_routes = {}
  local all_services = {}
  local js_blocks = {}
  local debug_js_blocks = {}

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
      -- Still replace any JSX placeholders inside plain Lua functions (e.g. helpers returning HTML)
      local function emit_static_jsx(node)
        if node.is_fragment then
          local parts = {}
          for _, c in ipairs(node.children) do
            if c.kind == "text" then parts[#parts + 1] = "__Html.escape(" .. lq(c.value) .. ")"
            elseif c.kind == "element" then parts[#parts + 1] = emit_static_jsx(c)
            elseif c.kind == "expr" then
              local code = c.code:gsub("__LYN_JSX_(%d+)__", function(sid) return emit_static_jsx(jsx_nodes[tonumber(sid)]) end)
              parts[#parts + 1] = "__Html.child(" .. code .. ")"
            end
          end
          return "__Html.fragment({" .. table.concat(parts, ", ") .. "})"
        end
        if node.is_component then
          local p_items = {}
          for _, a in ipairs(node.attrs) do
            if a.name ~= "key" and a.name ~= "permission" then
              local v = a.kind == "bool" and "true"
                or (a.kind == "string" and lq(a.value))
                or a.expr.code:gsub("__LYN_JSX_(%d+)__", function(sid) return emit_static_jsx(jsx_nodes[tonumber(sid)]) end)
              p_items[#p_items + 1] = "[" .. lq(a.name) .. "] = " .. v
            end
          end
          if #node.children > 0 then
            local c_parts = {}
            for _, c in ipairs(node.children) do
              if c.kind == "text" then c_parts[#c_parts + 1] = lq(c.value)
              elseif c.kind == "element" then c_parts[#c_parts + 1] = emit_static_jsx(c)
              elseif c.kind == "expr" then
                c_parts[#c_parts + 1] = c.code:gsub("__LYN_JSX_(%d+)__", function(sid) return emit_static_jsx(jsx_nodes[tonumber(sid)]) end)
              end
            end
            p_items[#p_items + 1] = "children = __Html.fragment({" .. table.concat(c_parts, ", ") .. "})"
          end
          local call_expr = "__CompReg.render(" .. lq(resolve_component(node.tag)) .. ", {" .. table.concat(p_items, ", ") .. "})"
          for _, a in ipairs(node.attrs) do
            if a.name == "permission" then
              local pk = a.kind == "string" and lq(a.value) or a.expr.code
              call_expr = "(__Perms.allowed(" .. pk .. ") and " .. call_expr .. " or __Html.raw(''))"
            end
          end
          return call_expr
        end
        local attr_parts = {}
        local perm_expr = nil
        for _, a in ipairs(node.attrs) do
          if a.name == "permission" then
            perm_expr = a.kind == "string" and lq(a.value) or a.expr.code
          elseif a.name ~= "key" and not is_event_attr(a.name) then
            local v = a.kind == "bool" and "true"
              or (a.kind == "string" and lq(a.value))
              or a.expr.code:gsub("__LYN_JSX_(%d+)__", function(sid) return emit_static_jsx(jsx_nodes[tonumber(sid)]) end)
            attr_parts[#attr_parts + 1] = "[" .. lq(a.name) .. "] = " .. v
          end
        end
        local c_parts = {}
        for _, c in ipairs(node.children) do
          if c.kind == "text" then c_parts[#c_parts + 1] = "__Html.escape(" .. lq(c.value) .. ")"
          elseif c.kind == "element" then c_parts[#c_parts + 1] = emit_static_jsx(c)
          elseif c.kind == "expr" then
            local code = c.code:gsub("__LYN_JSX_(%d+)__", function(sid) return emit_static_jsx(jsx_nodes[tonumber(sid)]) end)
            c_parts[#c_parts + 1] = "__Html.child(" .. code .. ")"
          end
        end
        local el = "__Html.element(" .. lq(node.tag) .. ", {" .. table.concat(attr_parts, ", ") .. "}, {" .. table.concat(c_parts, ", ") .. "})"
        if perm_expr then
          el = "(__Perms.allowed(" .. perm_expr .. ") and " .. el .. " or __Html.raw(''))"
        end
        return el
      end

      for li = fn.start_line, fn.end_line do
        if out_lines[li]:find("__LYN_JSX_", 1, true) then
          out_lines[li] = out_lines[li]:gsub("__LYN_JSX_(%d+)__", function(sid)
            return emit_static_jsx(jsx_nodes[tonumber(sid)])
          end)
        end
      end
    else
      -- COMPONENT COMPILATION
      local analysis = Analyzer.analyze_component(fn, jsx_nodes, src, path)

      for _, p in ipairs(analysis.permissions) do
        p.file = path
        p.component = fn.fqn
        all_permissions[#all_permissions + 1] = p
      end

      -- Record server functions referenced by live(...) declarations
      for _, lv in ipairs(analysis.lives) do
        if lv.rpc_fn then
          local resolved = resolve_server_fn(lv.rpc_fn)
          if resolved then
            server_functions[resolved] = true
            -- Rewrite the RPC name in live() call to resolved FQN (literal replace, no pattern magic)
            local needle = lq(lv.rpc_fn)
            local repl = lq(resolved)
            for idx_line, rep in pairs(analysis.rewritten_lines) do
              local s_pos, e_pos = rep:find(needle, 1, true)
              if s_pos then
                analysis.rewritten_lines[idx_line] = rep:sub(1, s_pos - 1) .. repl .. rep:sub(e_pos + 1)
              end
            end
          end
        end
      end

      -- Track JS bindings for interactive component
      local next_el_id = 0
      local next_text_id = 0
      local next_block_id = 0
      local next_handler_id = 0
      local js_events = {}    -- { el_id, event, fn_js }
      local js_texts = {}     -- { slot_id, fn_js }
      local js_attrs = {}     -- { el_id, attr, fn_js }
      local comp_blocks = {}  -- { slot_id, fn_js }
      local comp_handlers = {} -- { handler_id, fn_js }
      local captured_props = {}
      local used_nav = analysis.uses_page_path
      local mappings = {}

      local emit_jsx_js
      local function make_js_env(in_handler)
        return {
          states = analysis.state_map,
          props = analysis.props,
          derived = analysis.derived,
          derived_lines = analysis.derived_lines,
          calls = analysis.call_run_map,
          local_handlers = analysis.local_handlers,
          jsx_nodes = jsx_nodes,
          emit_jsx = emit_jsx_js,
          resolve_server_fn = resolve_server_fn,
          in_handler = in_handler == true,
          path = path,
          src = src,
          on_server_call = function(fqn) server_functions[fqn] = true end,
          on_nav = function() used_nav = true end,
          on_prop_read = function(name) captured_props[name] = true end,
        }
      end

      -- Compile local handlers into JS expressions first (so references to them inline cleanly)
      for _, lh in pairs(analysis.local_handlers) do
        local h_env = make_js_env(true)
        local js_fn, is_async = LuaToJs.transpile_expr(lh.lua_fn, h_env, fn.start_line + (lh.start_line or 0))
        lh.js_expr = js_fn
        lh.is_async = is_async or (js_fn:sub(1, 6) == "async ")
      end

      -- Browser-side JSX emitter -> __pe.h(...) / __pe.frag(...) + inline stateless local components
      emit_jsx_js = function(node, env)
        if node.is_fragment then
          local cjs = {}
          for _, c in ipairs(node.children) do
            if c.kind == "text" then cjs[#cjs + 1] = json.encode(c.value)
            elseif c.kind == "element" then cjs[#cjs + 1] = emit_jsx_js(c, env)
            elseif c.kind == "expr" then
              local ejs = LuaToJs.transpile_expr(c.code, env, line_at(c.offset))
              cjs[#cjs + 1] = "__pe.php.lua_text(" .. ejs .. ")"
            end
          end
          return "__pe.frag([" .. table.concat(cjs, ",") .. "])"
        end
        if node.is_component and local_comp_ast[node.tag] then
          local depth = (env.comp_depth or 0) + 1
          local active = env.comp_stack or {}
          if not active[node.tag] and depth <= 8 then
            local cfn = local_comp_ast[node.tag]
            -- Inlining would send the component's body to every visitor and skip its rules (H-48).
            if Analyzer.is_guarded(cfn.meta) then
              CompileError.raise("<" .. node.tag .. "> has rules about who may use it ("
                .. table.concat(Analyzer.guard_names(cfn.meta), ", ") .. ") and can't be used in markup that changes "
                .. "in the browser: its content would be sent to everyone. Render it outside the reactive expression, "
                .. "or fetch its data from a guarded server function with callServer()", src, node.offset or cfn.start_offset, path)
            end
            local perm_js = nil
            local key_js = nil
            local props_js = {}
            for _, a in ipairs(node.attrs) do
              if a.name == "permission" then
                perm_js = a.kind == "string" and json.encode(a.value) or LuaToJs.transpile_expr(a.expr.code, env, expr_line(a))
              elseif a.name == "key" then
                key_js = a.kind == "string" and json.encode(a.value) or (a.kind == "expr" and LuaToJs.transpile_expr(a.expr.code, env, expr_line(a)) or "true")
              elseif a.kind == "bool" then
                props_js[#props_js + 1] = json.encode(a.name) .. ":true"
              elseif a.kind == "string" then
                props_js[#props_js + 1] = json.encode(a.name) .. ":" .. json.encode(a.value)
              elseif a.kind == "expr" then
                local v_js = LuaToJs.transpile_expr(a.expr.code, env, expr_line(a))
                props_js[#props_js + 1] = json.encode(a.name) .. ":" .. v_js
              end
            end
            if #node.children > 0 then
              local cjs = {}
              for _, c in ipairs(node.children) do
                if c.kind == "text" then cjs[#cjs + 1] = json.encode(c.value)
                elseif c.kind == "element" then cjs[#cjs + 1] = emit_jsx_js(c, env)
                elseif c.kind == "expr" then cjs[#cjs + 1] = "__pe.php.lua_text(" .. LuaToJs.transpile_expr(c.code, env, line_at(c.offset)) .. ")" end
              end
              props_js[#props_js + 1] = '"children":__pe.frag(' .. table.concat(cjs, ",") .. ")"
            end
            local c_props = { children = true }
            for _, pn in ipairs(cfn.params or {}) do c_props[pn] = true end
            local next_stack = {}
            for k, v in pairs(active) do next_stack[k] = v end
            next_stack[node.tag] = true
            local pref = "__cp" .. tostring(depth)
            local child_comp_env = {
              states = {},
              props = c_props,
              prop_ref = pref,
              derived = {},
              calls = {},
              local_handlers = {},
              jsx_nodes = jsx_nodes,
              emit_jsx = emit_jsx_js,
              resolve_server_fn = resolve_server_fn,
              in_handler = false,
              path = path,
              src = src,
              comp_depth = depth,
              comp_stack = next_stack,
              on_server_call = env.on_server_call,
              on_nav = env.on_nav,
            }
            local fn_src = "function()\n" .. table.concat(cfn.body_lines or {}, "\n") .. "\nend"
            local body_fn_js = LuaToJs.transpile_expr(fn_src, child_comp_env)
            local render_fn = body_fn_js:gsub("^%(%)=>", "(" .. pref .. ")=>", 1)
            local call_c = "((" .. render_fn .. ")({" .. table.concat(props_js, ",") .. "}))"
            if key_js then
              call_c = "((__kv=>{if(__kv&&typeof __kv==='object')__kv.key=" .. key_js .. ";return __kv;})(" .. call_c .. "))"
            end
            if perm_js then
              return "(__pe.php.is_allowed(" .. perm_js .. ")?" .. call_c .. ":null)"
            end
            return call_c
          end
        end
        local perm_js = nil
        local props_js = {}
        for _, a in ipairs(node.attrs) do
          if a.name == "permission" then
            perm_js = a.kind == "string" and json.encode(a.value) or LuaToJs.transpile_expr(a.expr.code, env, expr_line(a))
          elseif a.kind == "bool" then
            props_js[#props_js + 1] = json.encode(a.name) .. ":true"
          elseif a.kind == "string" then
            props_js[#props_js + 1] = json.encode(a.name) .. ":" .. json.encode(a.value)
          elseif a.kind == "expr" then
            if is_event_attr(a.name) then
              local h_js = LuaToJs.transpile_handler(a.expr.code, env, expr_line(a))
              -- blocks.js invokes event props as fn(ctx.state, ctx.props, event), matching transpile_handler's (s,p,e) signature
              props_js[#props_js + 1] = json.encode(a.name) .. ":" .. h_js
            else
              local v_js = LuaToJs.transpile_expr(a.expr.code, env, expr_line(a))
              -- an element's attribute as the server writes it (a component's prop stays the value)
              if node.tag:match("^[a-z]") then v_js = lua_attr_js(a.name, v_js) end
              props_js[#props_js + 1] = json.encode(a.name) .. ":" .. v_js
            end
          end
        end
        local cjs = {}
        for _, c in ipairs(node.children) do
          if c.kind == "text" then cjs[#cjs + 1] = json.encode(c.value)
          elseif c.kind == "element" then cjs[#cjs + 1] = emit_jsx_js(c, env)
          elseif c.kind == "expr" then
            local ejs = LuaToJs.transpile_expr(c.code, env, line_at(c.offset))
            cjs[#cjs + 1] = "__pe.php.lua_text(" .. ejs .. ")"
          end
        end
        local tag_expr = json.encode(node.tag)
        local p_obj = #props_js > 0 and ("{" .. table.concat(props_js, ",") .. "}") or "null"
        local call_h
        if #cjs > 0 then
          call_h = "__pe.h(" .. tag_expr .. "," .. p_obj .. "," .. table.concat(cjs, ",") .. ")"
        else
          call_h = "__pe.h(" .. tag_expr .. "," .. p_obj .. ")"
        end
        if perm_js then
          return "(__pe.php.is_allowed(" .. perm_js .. ")?" .. call_h .. ":null)"
        end
        return call_h
      end

      -- Server-side JSX emitter (with hydration markers when interactive and not inside reactive block)
      local function emit_jsx_lua(node, inside_block)
        if node.is_fragment then
          local parts = {}
          for _, c in ipairs(node.children) do
            if c.kind == "text" then
              parts[#parts + 1] = lq(c.value)
            elseif c.kind == "element" then
              parts[#parts + 1] = emit_jsx_lua(c, inside_block)
            elseif c.kind == "expr" then
              local dep = (not inside_block) and expr_depends_on_reactive(c.code, analysis)
              local is_blk = is_block_expr(c, analysis)
              if dep and is_blk then
                local slot = next_block_id; next_block_id = next_block_id + 1
                local js_e = LuaToJs.transpile_expr(c.code, make_js_env(false), line_at(c.offset))
                comp_blocks[#comp_blocks + 1] = { id = slot, js = "(s,p)=>{" .. "return " .. js_e .. ";}" }
                local lua_c = c.code:gsub("__LYN_JSX_(%d+)__", function(sid) return emit_jsx_lua(jsx_nodes[tonumber(sid)], true) end)
                parts[#parts + 1] = "__pe:block(" .. slot .. ", " .. lua_c .. ")"
              elseif dep then
                local slot = next_text_id; next_text_id = next_text_id + 1
                local js_e = LuaToJs.transpile_expr(c.code, make_js_env(false), line_at(c.offset))
                js_texts[#js_texts + 1] = { id = slot, js = "(s,p)=>{" .. "return __pe.php.lua_text(" .. js_e .. ");}" }
                local lua_c = c.code:gsub("__LYN_JSX_(%d+)__", function(sid) return emit_jsx_lua(jsx_nodes[tonumber(sid)], true) end)
                parts[#parts + 1] = "__pe:text(" .. slot .. ", " .. lua_c .. ")"
              else
                local lua_c = c.code:gsub("__LYN_JSX_(%d+)__", function(sid) return emit_jsx_lua(jsx_nodes[tonumber(sid)], inside_block) end)
                parts[#parts + 1] = "__Html.raw(__Html.child(" .. lua_c .. "))"
              end
            end
          end
          return "__Html.fragment({" .. table.concat(parts, ", ") .. "})"
        end

        if node.is_component then
          local p_items = {}
          local perm_expr = nil
          for _, a in ipairs(node.attrs) do
            if a.name == "permission" then
              perm_expr = a.kind == "string" and lq(a.value) or a.expr.code
            elseif a.name ~= "key" then
              if a.kind == "expr" and is_event_attr(a.name) and analysis.interactive and not inside_block then
                local hid = next_handler_id; next_handler_id = next_handler_id + 1
                local h_js = LuaToJs.transpile_handler(a.expr.code, make_js_env(true), expr_line(a))
                comp_handlers[#comp_handlers + 1] = { id = hid, js = h_js }
                p_items[#p_items + 1] = "[" .. lq(a.name) .. "] = __pe:handler(" .. hid .. ")"
              else
                local v = a.kind == "bool" and "true"
                  or (a.kind == "string" and lq(a.value))
                  or a.expr.code:gsub("__LYN_JSX_(%d+)__", function(sid) return emit_jsx_lua(jsx_nodes[tonumber(sid)], inside_block) end)
                p_items[#p_items + 1] = "[" .. lq(a.name) .. "] = " .. v
              end
            end
          end
          if #node.children > 0 then
            local c_parts = {}
            for _, c in ipairs(node.children) do
              if c.kind == "text" then c_parts[#c_parts + 1] = lq(c.value)
              elseif c.kind == "element" then c_parts[#c_parts + 1] = emit_jsx_lua(c, inside_block)
              elseif c.kind == "expr" then
                c_parts[#c_parts + 1] = c.code:gsub("__LYN_JSX_(%d+)__", function(sid) return emit_jsx_lua(jsx_nodes[tonumber(sid)], inside_block) end)
              end
            end
            p_items[#p_items + 1] = "children = __Html.fragment({" .. table.concat(c_parts, ", ") .. "})"
          end
          local call_expr = "__CompReg.render(" .. lq(resolve_component(node.tag)) .. ", {" .. table.concat(p_items, ", ") .. "})"
          if perm_expr then
            call_expr = "(__Perms.allowed(" .. perm_expr .. ") and " .. call_expr .. " or __Html.raw(''))"
          end
          return call_expr
        end

        -- Standard HTML element
        local perm_expr = nil
        local attr_parts = {}
        local needs_el_id = false
        local el_events = {}
        local el_reactive_attrs = {}
        local forwarded_handlers = {}

        for _, a in ipairs(node.attrs) do
          if a.name == "permission" then
            perm_expr = a.kind == "string" and lq(a.value) or a.expr.code
          elseif a.name == "key" then
            -- Stripped on SSR
          elseif is_event_attr(a.name) then
            if a.kind == "expr" then
              local ev = dom_event_name(a.name)
              if not inside_block then
                -- Check if it's a forwarded Handler prop from parent (e.g. onClick={on_click})
                local trim_c = str.trim(a.expr.code)
                if not analysis.interactive and analysis.props[trim_c] then
                  forwarded_handlers[#forwarded_handlers + 1] = { ev = ev, expr = trim_c }
                elseif analysis.interactive then
                  -- Could still be a forwarded Handler at runtime if it's a simple prop name
                  if analysis.props[trim_c] and not analysis.local_handlers[trim_c] and analysis.call_run_map[trim_c] == nil then
                    forwarded_handlers[#forwarded_handlers + 1] = { ev = ev, expr = trim_c }
                  else
                    needs_el_id = true
                    local h_js = LuaToJs.transpile_handler(a.expr.code, make_js_env(true), expr_line(a))
                    local sline, scol = CompileError.line_col(src, a.offset)
                    mappings[#mappings + 1] = { gen_line = 1, gen_col = 1, src_line = sline, src_col = scol }
                    el_events[#el_events + 1] = { ev = ev, js = h_js }
                  end
                end
              end
            end
          else
            local v
            if a.kind == "bool" then
              v = "true"
            elseif a.kind == "string" then
              v = lq(a.value)
            elseif a.kind == "expr" then
              if not inside_block and expr_depends_on_reactive(a.expr.code, analysis) then
                needs_el_id = true
                local js_e = LuaToJs.transpile_expr(a.expr.code, make_js_env(false), expr_line(a))
                el_reactive_attrs[#el_reactive_attrs + 1] = { name = a.name, js = "(s,p)=>{" .. "return " .. lua_attr_js(a.name, js_e) .. ";}" }
              end
              v = a.expr.code:gsub("__LYN_JSX_(%d+)__", function(sid) return emit_jsx_lua(jsx_nodes[tonumber(sid)], true) end)
            end
            attr_parts[#attr_parts + 1] = "[" .. lq(a.name) .. "] = " .. v
          end
        end

        if needs_el_id then
          local eid = next_el_id; next_el_id = next_el_id + 1
          attr_parts[#attr_parts + 1] = '["data-pe-e"] = "' .. eid .. '"'
          for _, ev in ipairs(el_events) do
            js_events[#js_events + 1] = { id = eid, ev = ev.ev, js = ev.js }
          end
          for _, ra in ipairs(el_reactive_attrs) do
            js_attrs[#js_attrs + 1] = { id = eid, name = ra.name, js = ra.js }
          end
        end

        if #forwarded_handlers > 0 then
          local fh_exprs = {}
          for _, fh in ipairs(forwarded_handlers) do
            fh_exprs[#fh_exprs + 1] = "__Html.handler_attr(" .. fh.expr .. ", " .. lq(fh.ev) .. ")"
          end
          attr_parts[#attr_parts + 1] = '["data-pe-h"] = __Html.join_handlers({' .. table.concat(fh_exprs, ", ") .. "})"
        end

        local c_parts = {}
        for _, c in ipairs(node.children) do
          if c.kind == "text" then
            c_parts[#c_parts + 1] = lq(c.value)
          elseif c.kind == "element" then
            c_parts[#c_parts + 1] = emit_jsx_lua(c, inside_block)
          elseif c.kind == "expr" then
            local dep = (not inside_block) and expr_depends_on_reactive(c.code, analysis)
            local is_blk = is_block_expr(c, analysis)
            if dep and is_blk then
              local slot = next_block_id; next_block_id = next_block_id + 1
              local js_e = LuaToJs.transpile_expr(c.code, make_js_env(false), line_at(c.offset))
              comp_blocks[#comp_blocks + 1] = { id = slot, js = "(s,p)=>{" .. "return " .. js_e .. ";}" }
              local lua_c = c.code:gsub("__LYN_JSX_(%d+)__", function(sid) return emit_jsx_lua(jsx_nodes[tonumber(sid)], true) end)
              c_parts[#c_parts + 1] = "__pe:block(" .. slot .. ", " .. lua_c .. ")"
            elseif dep then
              local slot = next_text_id; next_text_id = next_text_id + 1
              local js_e = LuaToJs.transpile_expr(c.code, make_js_env(false), line_at(c.offset))
              js_texts[#js_texts + 1] = { id = slot, js = "(s,p)=>{" .. "return __pe.php.lua_text(" .. js_e .. ");}" }
              local lua_c = c.code:gsub("__LYN_JSX_(%d+)__", function(sid) return emit_jsx_lua(jsx_nodes[tonumber(sid)], true) end)
              c_parts[#c_parts + 1] = "__pe:text(" .. slot .. ", " .. lua_c .. ")"
            else
              local lua_c = c.code:gsub("__LYN_JSX_(%d+)__", function(sid) return emit_jsx_lua(jsx_nodes[tonumber(sid)], inside_block) end)
              c_parts[#c_parts + 1] = "__Html.raw(__Html.child(" .. lua_c .. "))"
            end
          end
        end

        local el = "__Html.element(" .. lq(node.tag) .. ", {" .. table.concat(attr_parts, ", ") .. "}, {" .. table.concat(c_parts, ", ") .. "})"
        if perm_expr then
          el = "(__Perms.allowed(" .. perm_expr .. ") and " .. el .. " or __Html.raw(''))"
        end
        return el
      end

      -- Rewrite component body lines in out_lines
      local body_start_idx = fn.start_line + 1
      local body_end_idx = fn.end_line - 1

      -- Prepend __pe initialization if interactive
      -- (on the line of `function Name(...)`, after a `;` so a comment there can't swallow it: lines stay aligned)
      local prologue = analysis.interactive and ("local __pe = __CompCtx.new(" .. lq(fn.fqn) .. ")") or ""
      if prologue ~= "" then
        local sig, rest = out_lines[fn.start_line]:match("^(%s*function%s+[%w_]+%s*%b())(.*)$")
        if sig then
          out_lines[fn.start_line] = sig .. " " .. prologue .. "; " .. rest
        else
          out_lines[fn.start_line] = out_lines[fn.start_line] .. "\n" .. prologue
        end
      end

      -- Rewrite individual body lines
      for bi = 1, #fn.body_lines do
        local abs_idx = fn.start_line + bi
        if analysis.blank_lines[bi] then
          out_lines[abs_idx] = ""
        elseif analysis.rewritten_lines[bi] then
          out_lines[abs_idx] = analysis.rewritten_lines[bi]
        else
          local l = out_lines[abs_idx]
          if l:find("__LYN_JSX_", 1, true) then
            l = l:gsub("__LYN_JSX_(%d+)__", function(sid)
              return emit_jsx_lua(jsx_nodes[tonumber(sid)], false)
            end)
            out_lines[abs_idx] = l
          end
        end
      end

      -- Markup on the line of `function Name(...)` or of its `end` (a component written on one line, DC-11): it
      -- renders on the server; a handler or state there can't be found, so that is an error, never a silent nothing
      for _, li in ipairs({ fn.start_line, fn.end_line }) do
        if out_lines[li]:find("__LYN_JSX_", 1, true) then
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
            if analysis.interactive or has_events(jsx_nodes[tonumber(sid)]) then
              CompileError.raise("Component " .. fn.name .. " has markup on the same line as `function " .. fn.name
                .. "(...)` or its `end`: put the body on lines of its own", src, fn.start_offset, path)
            end
          end
          out_lines[li] = out_lines[li]:gsub("__LYN_JSX_(%d+)__", function(sid)
            return emit_jsx_lua(jsx_nodes[tonumber(sid)], false)
          end)
        end
      end

      -- Wrap `return ...` in interactive component with `__pe:wrap(...)` + captured props!
      if analysis.interactive then
        local cap_items = {}
        local cap_keys = str.keys(captured_props)
        table.sort(cap_keys)
        for _, k in ipairs(cap_keys) do
          cap_items[#cap_items + 1] = "[" .. lq(k) .. "] = " .. k
        end
        local set_props_stmt = #cap_items > 0 and ("__pe:set_props({" .. table.concat(cap_items, ", ") .. "}); ") or ""

        -- Wrap top-level return statement in component body
        local rdepth = 0
        for bi = 1, #fn.body_lines do
          local abs_idx = fn.start_line + bi
          local l = out_lines[abs_idx]
          local tr = str.trim(l)
          if rdepth == 0 and tr == "return (" then
            -- Multi-line return ( ... )
            out_lines[abs_idx] = "  " .. set_props_stmt .. "return __pe:wrap("
          elseif rdepth == 0 and tr:match("^return%s+") then
            local ret_rest = tr:sub(8)
            out_lines[abs_idx] = "  " .. set_props_stmt .. "return __pe:wrap(" .. ret_rest .. ")"
          end
          local stripped = l:gsub('"(.-)"', '""'):gsub("'(.-)'", "''"):gsub("%-%-.*$", "")
          for w in stripped:gmatch("%f[%w_]([A-Za-z_][A-Za-z0-9_]*)%f[^%w_]") do
            if w == "function" or w == "if" or w == "for" or w == "while" or w == "repeat" then rdepth = rdepth + 1
            elseif w == "end" or w == "until" then rdepth = rdepth - 1 end
          end
        end
      end

      -- Build JS registration for interactive component
      local comp_js = ""
      local comp_debug_js = ""
      if analysis.interactive then
        local fields = {}
        -- events: { "0": { "click": fn } }
        if #js_events > 0 then
          local ev_entries = {}
          for _, ev in ipairs(js_events) do
            ev_entries[#ev_entries + 1] = "{el:" .. tostring(ev.id) .. ",event:" .. json.encode(ev.ev) .. ",fn:" .. ev.js .. "}"
          end
          fields[#fields + 1] = "events:[" .. table.concat(ev_entries, ",") .. "]"
        end
        if #js_texts > 0 then
          local t_entries = {}
          for _, tx in ipairs(js_texts) do
            t_entries[#t_entries + 1] = json.encode(tostring(tx.id)) .. ":" .. tx.js
          end
          fields[#fields + 1] = "texts:{" .. table.concat(t_entries, ",") .. "}"
        end
        if #js_attrs > 0 then
          local a_entries = {}
          for _, at in ipairs(js_attrs) do
            a_entries[#a_entries + 1] = "{el:" .. tostring(at.id) .. ",attr:" .. json.encode(at.name) .. ",fn:" .. at.js .. "}"
          end
          fields[#fields + 1] = "attrs:[" .. table.concat(a_entries, ",") .. "]"
        end
        if #comp_blocks > 0 then
          local b_entries = {}
          for _, b in ipairs(comp_blocks) do
            b_entries[#b_entries + 1] = json.encode(tostring(b.id)) .. ":" .. b.js
          end
          fields[#fields + 1] = "blocks:{" .. table.concat(b_entries, ",") .. "}"
        end
        if #comp_handlers > 0 then
          local h_entries = {}
          for _, h in ipairs(comp_handlers) do
            h_entries[#h_entries + 1] = json.encode(tostring(h.id)) .. ":" .. h.js
          end
          fields[#fields + 1] = "handlers:{" .. table.concat(h_entries, ",") .. "}"
        end
        if next(analysis.context_map) ~= nil then
          fields[#fields + 1] = "context:" .. json.encode(analysis.context_map)
        end
        if #analysis.lives > 0 then
          fields[#fields + 1] = "live:true"
        end
        if #analysis.calls > 0 then
          local call_specs = {}
          local env_c = make_js_env(true)
          for _, c in ipairs(analysis.calls) do
            local opts_js = LuaToJs.transpile_expr(c.opts_expr, env_c, c.line)
            -- Format expected by runtime/call.js: { vars = { data, status, error, loading, progress, errorData, code },
            -- url | fn, method, headers, body, credentials, lazy }
            local slot_keys = { "data", "status", "error", "loading", false, "progress", "errorData", "code" }
            local vars_js = {}
            for s_idx = 1, 8 do
              if slot_keys[s_idx] and c.slots[s_idx] then
                vars_js[#vars_js + 1] = slot_keys[s_idx] .. ":" .. json.encode(c.slots[s_idx])
              end
            end
            local target = str.trim(c.target_expr)
            local server_fqn = target:match("^[A-Za-z_][A-Za-z0-9_%.]*$") and resolve_server_fn(target)
            local is_cb = server_fqn or target:match("^function%s*%(") or target:find("=>", 1, true) ~= nil
            local spec_parts = {
              "vars:{" .. table.concat(vars_js, ",") .. "}",
            }
            if server_fqn then
              -- A server function: run(...) calls it with run's arguments (an RPC, like calling it in a handler)
              if env_c.on_server_call then env_c.on_server_call(server_fqn) end
              spec_parts[#spec_parts + 1] = "fn:(s,p,...__a)=>window.__lyn.callServer(" .. json.encode(server_fqn) .. ",__a)"
            elseif is_cb then
              local target_js = LuaToJs.transpile_expr(c.target_expr, env_c, c.line)
              spec_parts[#spec_parts + 1] = "fn:(s,p,...__a)=>(" .. target_js .. ")(...__a)"
            else
              local target_js = LuaToJs.transpile_expr(c.target_expr, env_c, c.line)
              spec_parts[#spec_parts + 1] = "url:(s,p)=>(" .. target_js .. ")"
            end
            local o = "(" .. opts_js .. ")"
            spec_parts[#spec_parts + 1] = "method:(s,p)=>(" .. o .. ".method||'GET')"
            spec_parts[#spec_parts + 1] = "headers:(s,p)=>(" .. o .. ".headers||null)"
            spec_parts[#spec_parts + 1] = "body:(s,p)=>(" .. o .. ".body??undefined)"
            -- fetch() takes "omit", "same-origin" or "include": the browser's default when the option is left out
            spec_parts[#spec_parts + 1] = "credentials:(s,p)=>(" .. o .. ".credentials||'same-origin')"
            -- lazy: as given; else a function target waits for run(), and so does a URL with a method other than GET/HEAD
            local default_lazy = is_cb and "true"
              or ("!['GET','HEAD'].includes(String(" .. o .. ".method||'GET').toUpperCase())")
            spec_parts[#spec_parts + 1] = "lazy:(s,p)=>(" .. o .. ".lazy!=null?" .. o .. ".lazy!==false:" .. default_lazy .. ")"
            call_specs[#call_specs + 1] = "{" .. table.concat(spec_parts, ",") .. "}"
          end
          fields[#fields + 1] = "calls:[" .. table.concat(call_specs, ",") .. "]"
        end
        if #analysis.page_effects > 0 then
          local pe_list = {}
          local env_p = make_js_env(false)
          for _, pe in ipairs(analysis.page_effects) do
            local p_js = LuaToJs.transpile_expr(pe.expr, env_p, pe.line)
            pe_list[#pe_list + 1] = "{kind:" .. json.encode(pe.kind) .. ",fn:(s,p)=>{" .. "return " .. p_js .. ";}}"
          end
          fields[#fields + 1] = "page:[" .. table.concat(pe_list, ",") .. "]"
        end
        if used_nav then
          fields[#fields + 1] = "nav:true"
        end

        -- All of a page's component code goes in one script: lyn.guard() runs each component's on its own, so one
        -- that throws while the script runs is reported with its name and the components after it still register
        local raw_reg = "window.__lyn.guard(" .. json.encode(fn.fqn) .. ",()=>{window.__lyn.register("
          .. json.encode(fn.fqn) .. ",{" .. table.concat(fields, ",") .. "});});"
        comp_js = SourceMap.minify_js(raw_reg)
        comp_debug_js = SourceMap.inline_debug_js(raw_reg, path, fn.fqn, src, mappings)
        js_blocks[#js_blocks + 1] = comp_js
        debug_js_blocks[#debug_js_blocks + 1] = comp_debug_js
      end

      compiled_components[#compiled_components + 1] = {
        name = fn.name,
        fqn = fn.fqn,
        params = fn.params,
        interactive = analysis.interactive,
        js = comp_js,
        debug_js = comp_debug_js,
        line = fn.start_line,
        meta = fn.meta,
      }
    end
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
    permissions = all_permissions,
    services = all_services,
  }
end

return M
