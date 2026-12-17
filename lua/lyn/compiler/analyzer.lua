-- Top-level .lynl file & component analyzer: discovers functions, annotations, params,
-- state/context/live/call declarations, local handlers, derived expressions, Page effects, and RBAC permissions.
local CompileError = require("lyn.compiler.compile_error")
local str = require("lyn.util.str")

local M = {}

-- Annotation arguments are data (strings, numbers, booleans, tables). The file may be someone else's (the component
-- explorer compiles previews, editors open any folder), and an expression such as ("x"):rep(1e9) or an endless loop
-- in a function would hang the compiler, so anything that can call, loop or hide code is refused before loading.
local function is_plain_data(code)
  local i, n = 1, #code
  while i <= n do
    local c = code:sub(i, i)
    if c == '"' or c == "'" then
      i = i + 1
      while true do
        local q = code:find("[\\" .. c .. "]", i)
        if not q then return false end
        if code:sub(q, q) == c then i = q + 1; break end
        i = q + 2
      end
    elseif c == "(" or c == ":" or c == ";" or (c == "-" and code:sub(i, i + 1) == "--") or code:find("^%[=*%[", i) then
      return false
    elseif c == "^" or (c == "." and code:sub(i, i + 1) == "..") then
      return false
    else
      i = i + 1
    end
  end
  return true
end

local function has_infinite(v)
  if type(v) == "number" then return v ~= v or v == math.huge or v == -math.huge end
  if type(v) == "table" then
    for k, x in pairs(v) do
      if has_infinite(k) or has_infinite(x) then return true end
    end
  end
  return false
end

local function eval_annotation_args(raw_args, src, offset, path)
  local trimmed = str.trim(raw_args or "")
  if trimmed == "" then return {} end
  if not is_plain_data(trimmed) then
    CompileError.raise("Annotation arguments must be plain values (strings, numbers, booleans, tables)", src, offset, path)
  end
  local chunk, err = load("return {" .. trimmed .. "}", "annotation", "t")
  if not chunk then
    CompileError.raise("Invalid annotation arguments: " .. tostring(err), src, offset, path)
  end
  -- Evaluate inside safe empty sandbox (no globals)
  setfenv(chunk, {
    true_val = true,
  })
  local ok, res = pcall(chunk)
  if not ok then
    CompileError.raise("Failed to evaluate annotation: " .. tostring(res), src, offset, path)
  end
  if has_infinite(res) then CompileError.raise("Number out of range in annotation", src, offset, path) end
  return res
end

local function parse_annotations_above(lines, func_line, src, path)
  local meta = {
    routes = {},
    auth = nil,
    rate_limit = nil,
    middlewares = {},
    permissions = {},
    admin = nil,
    service = nil,
    param_hints = {},
    doc = "",
  }
  local doc_lines = {}
  local l = func_line - 1
  local block = {}
  while l >= 1 do
    local t = str.trim(lines[l])
    if t == "" then
      if #block > 0 then break end
    elseif t:sub(1, 2) == "--" then
      block[#block + 1] = { line = l, text = str.trim(t:sub(3)) }
    else
      break
    end
    l = l - 1
  end

  -- Reverse to top-down order
  for i = #block, 1, -1 do
    local entry = block[i]
    local txt = entry.text
    local tag, rest = txt:match("^@([A-Za-z_][A-Za-z0-9_]*)(.*)$")
    if tag then
      local args_raw = rest:match("^%s*%((.*)%)%s*$")
      local tlow = tag:lower()
      if tlow == "route" then
        local args = eval_annotation_args(args_raw or "", src, 1, path)
        local rpath, ropts
        if type(args[1]) == "string" and type(args[2]) == "string" then
          ropts = { method = args[1]:upper() }
          rpath = args[2]
        elseif type(args[1]) == "string" then
          rpath = args[1]
          ropts = type(args[2]) == "table" and args[2] or args
        elseif type(args[1]) == "table" then
          rpath = args[1].path or args[1][1]
          ropts = args[1]
        elseif type(args.path) == "string" then
          rpath = args.path
          ropts = args
        end
        if rpath then
          meta.routes[#meta.routes + 1] = {
            path = rpath,
            method = (ropts.method or "GET"):upper(),
          }
        end
      elseif tlow == "auth" then
        local args = eval_annotation_args(args_raw or "", src, 1, path)
        local tbl = type(args[1]) == "table" and args[1] or args
        meta.auth = { ability = tbl.ability or args[1], redirect = tbl.redirect or args[2] }
      elseif tlow == "rate_limit" or tlow == "ratelimit" then
        local args = eval_annotation_args(args_raw or "", src, 1, path)
        local tbl = type(args[1]) == "table" and args[1] or args
        meta.rate_limit = {
          max = tonumber(tbl.max or args[1]) or 60,
          decay = tonumber(tbl.decay or tbl.decay_seconds or tbl.decaySeconds or args[2]) or 60,
        }
      elseif tlow == "csrf" then
        -- @csrf(false): a cross-origin API endpoint (Bearer tokens / its own checks); skips the Origin check (H-07)
        local args = eval_annotation_args(args_raw or "", src, 1, path)
        meta.csrf = args[1] ~= false
      elseif tlow == "middleware" then
        local args = eval_annotation_args(args_raw or "", src, 1, path)
        for _, mw in ipairs(args) do
          meta.middlewares[#meta.middlewares + 1] = tostring(mw)
        end
      elseif tlow == "permission" then
        local args = eval_annotation_args(args_raw or "", src, 1, path)
        local tbl = type(args[1]) == "table" and args[1] or args
        local key = tbl.key or (type(args[1]) == "string" and args[1] or nil)
        local opts = type(args[2]) == "table" and args[2] or tbl
        if type(key) == "string" and key ~= "" then
          meta.permissions[#meta.permissions + 1] = {
            key = key,
            label = opts.label or "",
            group = opts.group or "",
            description = opts.description or "",
            fallback = opts.fallback or "",
            enforce = opts.enforce ~= false,
            line = entry.line,
          }
        end
      elseif tlow == "admin" then
        local args = eval_annotation_args(args_raw or "", src, 1, path)
        local opts = type(args[1]) == "table" and args[1] or args
        meta.admin = opts
      elseif tlow == "service" then
        local args = eval_annotation_args(args_raw or "", src, 1, path)
        local name = (type(args[1]) == "table" and args[1].name) or args.name or args[1]
        if type(name) == "string" and name ~= "" then
          meta.service = name
        end
      elseif tlow == "param" then
        -- Format: -- @param name type [= default]
        local pname, ptype, pdef = rest:match("^%s*([A-Za-z_][A-Za-z0-9_]*)%s+([A-Za-z0-9_|?]+)%s*=%s*(.+)$")
        if not pname then
          pname, ptype = rest:match("^%s*([A-Za-z_][A-Za-z0-9_]*)%s+([A-Za-z0-9_|?]+)%s*$")
        end
        if pname then
          local nullable = false
          if ptype:sub(1, 1) == "?" then
            nullable = true
            ptype = ptype:sub(2)
          end
          local def_val = nil
          local has_def = false
          if pdef then
            has_def = true
            local c = is_plain_data(pdef) and load("return " .. pdef, "default", "t") or nil
            if c then
              setfenv(c, {})
              local ok, v = pcall(c)
              if ok then def_val = v end
            end
          end
          meta.param_hints[pname] = {
            type = ptype,
            nullable = nullable,
            optional = has_def or nullable,
            has_default = has_def,
            default = def_val,
          }
        end
      end
    elseif txt ~= "" then
      doc_lines[#doc_lines + 1] = txt
    end
  end

  if #doc_lines > 0 then
    meta.doc = doc_lines[1]
  end
  return meta
end

-- Find top-level `function Name(...) ... end` declarations in extracted template Lua source.
function M.discover_functions(template, src, path)
  local lines = str.split(template:gsub("\r\n", "\n"), "\n")
  local funcs = {}
  local i = 1
  local n = #lines

  -- Track line byte offsets
  local line_offsets = {}
  local off = 1
  for idx = 1, n do
    line_offsets[idx] = off
    off = off + #lines[idx] + 1
  end

  local function count_depth_delta(code_line)
    -- Strip single-line comments and strings before counting Lua block openers/closers
    local stripped = code_line
      :gsub('"(.-)"', '""')
      :gsub("'(.-)'", "''")
      :gsub("%-%-.*$", "")
    local delta = 0
    for word in stripped:gmatch("%f[%w_]([A-Za-z_][A-Za-z0-9_]*)%f[^%w_]") do
      if word == "function" or word == "if" or word == "for" or word == "while" or word == "repeat" then
        delta = delta + 1
      elseif word == "end" or word == "until" then
        delta = delta - 1
      end
    end
    return delta
  end

  while i <= n do
    local line = lines[i]
    local fname, params_raw = line:match("^function%s+([A-Za-z_][A-Za-z0-9_]*)%s*%(([^)]*)%)")
    if fname then
      local start_line = i
      local depth = count_depth_delta(line)
      local j = i + 1
      while j <= n and depth > 0 do
        depth = depth + count_depth_delta(lines[j])
        j = j + 1
      end
      local end_line = j - 1
      local body_lines = {}
      for k = start_line + 1, end_line - 1 do
        body_lines[#body_lines + 1] = lines[k]
      end
      local meta = parse_annotations_above(lines, start_line, src, path)
      local params = {}
      for p in (params_raw or ""):gmatch("[^,]+") do
        local pn = str.trim(p)
        if pn ~= "" and pn ~= "..." then
          local hint = meta.param_hints[pn] or {}
          local low_t = (hint.type or "mixed"):lower()
          params[#params + 1] = {
            name = pn,
            type = hint.type or "mixed",
            nullable = hint.nullable == true,
            optional = hint.optional == true,
            has_default = hint.has_default == true,
            default = hint.default,
            is_request = low_t == "request",
            is_upload = low_t == "uploadedfile" or low_t == "file",
          }
        end
      end
      if (params_raw or ""):find("...", 1, true) then meta.variadic = true end
      funcs[#funcs + 1] = {
        name = fname,
        is_component = fname:sub(1, 1):match("[A-Z]") ~= nil,
        params = params,
        params_raw = params_raw or "",
        start_line = start_line,
        end_line = end_line,
        start_offset = line_offsets[start_line] or 1,
        body = table.concat(body_lines, "\n"),
        body_lines = body_lines,
        meta = meta,
      }
      i = end_line + 1
    else
      i = i + 1
    end
  end

  return funcs, lines
end

-- Extract top-level reactive declarations, local handlers, derived locals, and Page effects in a component body.
function M.analyze_component(fn_info, jsx_nodes, src, path)
  local analysis = {
    states = {},          -- ordered list of { name, init_expr, line }
    state_map = {},       -- name -> entry
    contexts = {},        -- ordered list of { name, key, default_expr, line }
    context_map = {},     -- name -> key
    lives = {},           -- ordered list of { name, mode='auto'|'channel', channel_expr?, init_expr, rpc_fn?, rpc_args?, line }
    calls = {},           -- ordered list of { idx, vars={data,status,error,loading,run,progress}, target_expr, opts_expr, line }
    call_run_map = {},    -- run_var -> idx
    local_handlers = {},  -- name -> { params, body, is_fn }
    derived = {},         -- name -> expr
    props = {},           -- name -> true (params + non-state locals)
    page_effects = {},    -- { kind='title'|'head'|'redirect', expr, line }
    uses_page_path = false,
    permissions = {},     -- discovered permission objects in component
    rewritten_lines = {}, -- line_idx (1-based in body_lines) -> replacement Lua line
    blank_lines = {},     -- line_idx -> true (for inlined local handlers)
    interactive = false,
  }

  local param_set = {}
  for _, p in ipairs(fn_info.params) do
    param_set[p.name] = true
    analysis.props[p.name] = true
  end

  local blines = fn_info.body_lines
  local n = #blines
  local depth = 0

  local function register_state_name(name, line_no, kind)
    if param_set[name] then
      CompileError.raise(kind .. "() variable '" .. name .. "' collides with component parameter", src, fn_info.start_offset, path)
    end
    if analysis.state_map[name] then
      CompileError.raise("Duplicate reactive state variable '" .. name .. "'", src, fn_info.start_offset, path)
    end
    analysis.state_map[name] = { name = name, kind = kind, line = line_no }
    analysis.interactive = true
  end

  local function line_depth_delta(line)
    local stripped = line:gsub('"(.-)"', '""'):gsub("'(.-)'", "''"):gsub("%-%-.*$", "")
    local d = 0
    for w in stripped:gmatch("%f[%w_]([A-Za-z_][A-Za-z0-9_]*)%f[^%w_]") do
      if w == "function" or w == "if" or w == "for" or w == "while" or w == "repeat" then
        d = d + 1
      elseif w == "end" or w == "until" then
        d = d - 1
      end
    end
    return d
  end

  -- Pre-scan event handlers & local handler bodies for mutated top-level locals so
  -- both explicit `local x = state(0)` and plain `local x = 0` mutated in handlers become reactive state!
  local mutated_vars = {}
  local function scan_mutations_in_code(code)
    if type(code) ~= "string" then return end
    -- Strip strings and comments first, then mask contents of { ... } and ( ... ) so table keys `{ k = v }` never match!
    local cleaned = code:gsub('"(.-)"', '""'):gsub("'(.-)'", "''"):gsub("%-%-[^\n]*", "")
    local out = {}
    local bdepth = 0
    local pdepth = 0
    for idx = 1, #cleaned do
      local ch = cleaned:sub(idx, idx)
      if ch == "{" then bdepth = bdepth + 1; out[idx] = " "
      elseif ch == "}" then if bdepth > 0 then bdepth = bdepth - 1 end; out[idx] = " "
      elseif ch == "(" then pdepth = pdepth + 1; out[idx] = " "
      elseif ch == ")" then if pdepth > 0 then pdepth = pdepth - 1 end; out[idx] = " "
      elseif bdepth > 0 or pdepth > 0 then out[idx] = " "
      else out[idx] = ch end
    end
    local flat = table.concat(out)
    for stmt in flat:gmatch("[^\n;]+") do
      local tr = str.trim(stmt)
      -- Also split inline `function() x = 1 end`, `if ... then x = 1 end`, `else x = 1`, `do x = 1`, `=> x = 1`
      tr = tr:gsub("%f[%w_]function%f[^%w_]", "\n")
        :gsub("=>", "\n")
        :gsub("%f[%w_]then%f[^%w_]", "\n")
        :gsub("%f[%w_]do%f[^%w_]", "\n")
        :gsub("%f[%w_]else%f[^%w_]", "\n")
      for part in tr:gmatch("[^\n]+") do
        local p = str.trim(part)
        if not p:match("^local%s+") then
          local lhs = p:match("^([A-Za-z_][A-Za-z0-9_]*)%s*=%s*[^=]")
          if lhs then
            mutated_vars[lhs] = true
          end
        end
      end
    end
  end
  local function scan_jsx_mutations(node)
    if not node or node.kind ~= "element" then return end
    for _, attr in ipairs(node.attrs or {}) do
      if attr.kind == "expr" then
        if attr.name:match("^on[A-Z]") then
          scan_mutations_in_code(attr.expr.code)
        end
        for _, sub in pairs(attr.expr.jsx or {}) do scan_jsx_mutations(sub) end
      end
    end
    for _, ch in ipairs(node.children or {}) do
      if ch.kind == "element" then scan_jsx_mutations(ch)
      elseif ch.kind == "expr" then
        for _, sub in pairs(ch.jsx or {}) do scan_jsx_mutations(sub) end
      end
    end
  end
  for id in fn_info.body:gmatch("__LYN_JSX_(%d+)__") do
    scan_jsx_mutations(jsx_nodes[tonumber(id)])
  end
  do
    local ld = 0
    local in_lh = false
    for idx = 1, n do
      local l = blines[idx]
      local tr = str.trim(l)
      if ld == 0 and tr:match("^local%s+function%s+[A-Za-z_]") then
        in_lh = true
      elseif in_lh then
        scan_mutations_in_code(l)
      end
      ld = ld + line_depth_delta(l)
      if ld <= 0 then ld = 0; in_lh = false end
    end
  end

  local function bracket_delta(s)
    local d = 0
    local idx = 1
    local len = #s
    local in_q = nil
    while idx <= len do
      local ch = s:sub(idx, idx)
      if in_q then
        if ch == "\\" then idx = idx + 1
        elseif ch == in_q then in_q = nil end
      elseif ch == "-" and s:sub(idx + 1, idx + 1) == "-" then
        break
      elseif ch == '"' or ch == "'" then
        in_q = ch
      elseif ch == "(" or ch == "{" or ch == "[" then
        d = d + 1
      elseif ch == ")" or ch == "}" or ch == "]" then
        d = d - 1
      end
      idx = idx + 1
    end
    return d
  end

  local function collect_balanced(start_i, first_rhs)
    local bal = bracket_delta(first_rhs)
    if bal <= 0 then return first_rhs, start_i end
    local parts = { first_rhs }
    local j = start_i
    while bal > 0 and j < n do
      j = j + 1
      parts[#parts + 1] = blines[j]
      bal = bal + bracket_delta(blines[j])
    end
    return table.concat(parts, "\n"), j
  end

  local i = 1
  while i <= n do
    local line = blines[i]
    local trimmed = str.trim(line)
    local abs_line = fn_info.start_line + i

    -- Discover inline is_allowed('key') / isAllowed('key') calls anywhere in body
    for pkey in line:gmatch("is_?[Aa]llowed%s*%(%s*['\"]([^'\"]+)['\"]%s*%)") do
      analysis.permissions[#analysis.permissions + 1] = {
        key = pkey,
        kind = "component_body",
        component = fn_info.name,
        line = abs_line,
      }
    end

    if line:find("Page%.path%s*%(%s*%)") then
      analysis.uses_page_path = true
    end

    if depth == 0 then
      -- 1. local x = state(init) / use_state(init)
      local s_name, s_fn, s_arg = trimmed:match("^local%s+([A-Za-z_][A-Za-z0-9_]*)%s*=%s*(u?s?e?_?state)%s*%((.*)%)$")
      if s_name and (s_fn == "state" or s_fn == "use_state") then
        register_state_name(s_name, abs_line, "state")
        local init_expr = str.trim(s_arg)
        if init_expr == "" then init_expr = "nil" end
        analysis.states[#analysis.states + 1] = { name = s_name, init_expr = init_expr, line = abs_line }
        analysis.rewritten_lines[i] = "  local " .. s_name .. " = __pe:state(" .. string.format("%q", s_name) .. ", " .. init_expr .. ")"
        i = i + 1
      else
        -- 2. local x = context("key", default)
        local c_name, c_args = trimmed:match("^local%s+([A-Za-z_][A-Za-z0-9_]*)%s*=%s*context%s*%((.*)%)$")
        if c_name then
          local c_key, c_def = c_args:match("^%s*['\"]([^'\"]+)['\"]%s*,%s*(.+)$")
          if not c_key then
            c_key = c_args:match("^%s*['\"]([^'\"]+)['\"]%s*$")
            c_def = "nil"
          end
          if not c_key or not c_key:match("^[A-Za-z_][A-Za-z0-9_%.%-]*$") then
            CompileError.raise("context() requires a valid string key (letters, digits, _, ., -)", src, fn_info.start_offset, path)
          end
          register_state_name(c_name, abs_line, "context")
          analysis.contexts[#analysis.contexts + 1] = { name = c_name, key = c_key, default_expr = c_def, line = abs_line }
          analysis.context_map[c_name] = c_key
          analysis.rewritten_lines[i] = "  local " .. c_name .. " = __pe:context(" .. string.format("%q", c_name) .. ", " .. string.format("%q", c_key) .. ", " .. c_def .. ")"
          i = i + 1
        else
          -- 3. local x = live(...)
          local l_name, l_args = trimmed:match("^local%s+([A-Za-z_][A-Za-z0-9_]*)%s*=%s*live%s*%((.*)%)$")
          if l_name then
            register_state_name(l_name, abs_line, "live")
            -- Split top-level comma in l_args
            local parts = {}
            local cur = {}
            local pd = 0
            local in_q = nil
            for ci = 1, #l_args do
              local ch = l_args:sub(ci, ci)
              if in_q then
                cur[#cur + 1] = ch
                if ch == in_q and l_args:sub(ci - 1, ci - 1) ~= "\\" then in_q = nil end
              elseif ch == '"' or ch == "'" then
                in_q = ch; cur[#cur + 1] = ch
              elseif ch == "(" or ch == "{" or ch == "[" then
                pd = pd + 1; cur[#cur + 1] = ch
              elseif ch == ")" or ch == "}" or ch == "]" then
                pd = pd - 1; cur[#cur + 1] = ch
              elseif ch == "," and pd == 0 then
                parts[#parts + 1] = str.trim(table.concat(cur))
                cur = {}
              else
                cur[#cur + 1] = ch
              end
            end
            parts[#parts + 1] = str.trim(table.concat(cur))

            local mode, ch_expr, init_expr
            if #parts >= 2 then
              mode = "channel"
              ch_expr = parts[1]
              init_expr = parts[2]
            else
              mode = "auto"
              init_expr = parts[1]
            end
            local rpc_fn, rpc_args = init_expr:match("^([a-z_][A-Za-z0-9_]*)%s*%((.*)%)$")
            local entry = {
              name = l_name,
              mode = mode,
              channel_expr = ch_expr,
              init_expr = init_expr,
              rpc_fn = rpc_fn,
              rpc_args = rpc_args,
              line = abs_line,
            }
            analysis.lives[#analysis.lives + 1] = entry
            if mode == "auto" then
              local rpc_tail = rpc_fn and (", " .. string.format("%q", rpc_fn) .. ", {" .. (rpc_args or "") .. "}") or ""
              analysis.rewritten_lines[i] = "  local " .. l_name .. " = __pe:live_auto(" .. string.format("%q", l_name) .. ", function() return " .. init_expr .. " end" .. rpc_tail .. ")"
            else
              local rpc_tail = rpc_fn and (", " .. string.format("%q", rpc_fn) .. ", {" .. (rpc_args or "") .. "}") or ""
              analysis.rewritten_lines[i] = "  local " .. l_name .. " = __pe:live(" .. string.format("%q", l_name) .. ", " .. ch_expr .. ", " .. init_expr .. rpc_tail .. ")"
            end
            i = i + 1
          else
            -- 4. local d, st, err, ld, run, prog = call(target, opts)
            local lhs_vars, call_args = trimmed:match("^local%s+([A-Za-z0-9_,%s]+)%s*=%s*call%s*%((.*)%)$")
            if lhs_vars then
              local slots = {}
              for v in lhs_vars:gmatch("[^,]+") do
                slots[#slots + 1] = str.trim(v)
              end
              if #slots < 1 or #slots > 6 then
                CompileError.raise("call() destructures between 1 and 6 variables", src, fn_info.start_offset, path)
              end
              -- Split call_args into target_expr and optional opts table
              local target_expr, opts_expr
              local pd, in_q, split_at = 0, nil, nil
              for ci = 1, #call_args do
                local ch = call_args:sub(ci, ci)
                if in_q then
                  if ch == in_q and call_args:sub(ci - 1, ci - 1) ~= "\\" then in_q = nil end
                elseif ch == '"' or ch == "'" then in_q = ch
                elseif ch == "(" or ch == "{" or ch == "[" then pd = pd + 1
                elseif ch == ")" or ch == "}" or ch == "]" then pd = pd - 1
                elseif ch == "," and pd == 0 then split_at = ci; break end
              end
              if split_at then
                target_expr = str.trim(call_args:sub(1, split_at - 1))
                opts_expr = str.trim(call_args:sub(split_at + 1))
              else
                target_expr = str.trim(call_args)
                opts_expr = "{}"
              end

              local call_idx = #analysis.calls -- 0-based for JS runtime call.js!
              local slot_names = {}
              for s_idx = 1, 6 do
                local vn = slots[s_idx]
                if vn and vn ~= "" and vn ~= "_" then
                  slot_names[s_idx] = vn
                  if s_idx == 5 then
                    analysis.call_run_map[vn] = call_idx
                  else
                    register_state_name(vn, abs_line, "call")
                  end
                end
              end
              analysis.interactive = true
              analysis.calls[#analysis.calls + 1] = {
                idx = call_idx,
                slots = slot_names,
                target_expr = target_expr,
                opts_expr = opts_expr,
                line = abs_line,
              }
              -- Emit Lua declaration
              local vars_tbl = {}
              for s_idx = 1, 6 do
                vars_tbl[s_idx] = slot_names[s_idx] and string.format("%q", slot_names[s_idx]) or "false"
              end
              local lhs_decl = {}
              for s_idx = 1, #slots do lhs_decl[s_idx] = slots[s_idx] end
              analysis.rewritten_lines[i] = "  local " .. table.concat(lhs_decl, ", ")
                .. " = __pe:call({" .. table.concat(vars_tbl, ", ") .. "}, " .. opts_expr .. ")"
              i = i + 1
            else
              -- 5. Local handler: `local function inc(...) ... end`
              local lh_name, lh_params = trimmed:match("^local%s+function%s+([A-Za-z_][A-Za-z0-9_]*)%s*%(([^)]*)%)")
              if lh_name then
                local start_i = i
                local d = line_depth_delta(line)
                local body_l = {}
                local j = i + 1
                while j <= n and d > 0 do
                  local nxt_d = d + line_depth_delta(blines[j])
                  if nxt_d > 0 then
                    body_l[#body_l + 1] = blines[j]
                  end
                  d = nxt_d
                  j = j + 1
                end
                for bl_i = start_i, j - 1 do
                  analysis.blank_lines[bl_i] = true
                end
                analysis.local_handlers[lh_name] = {
                  name = lh_name,
                  params = lh_params or "",
                  lua_fn = "function(" .. (lh_params or "") .. ")\n" .. table.concat(body_l, "\n") .. "\nend",
                  start_line = start_i,
                  end_line = j - 1,
                }
                i = j
              else
                -- 6. Local arrow/closure handler: `local inc = (...) => ...`
                local av_name, av_rhs = trimmed:match("^local%s+([A-Za-z_][A-Za-z0-9_]*)%s*=%s*(.+)$")
                if av_name and av_rhs:find("=>", 1, true) then
                  analysis.local_handlers[av_name] = {
                    name = av_name,
                    lua_fn = av_rhs,
                    start_line = i,
                    end_line = i,
                  }
                  analysis.blank_lines[i] = true
                  i = i + 1
                else
                  -- 7. Regular top-level local: promote to reactive state if mutated in handlers, else derived or prop!
                  local loc_name, loc_rhs = trimmed:match("^local%s+([A-Za-z_][A-Za-z0-9_]*)%s*=%s*(.+)$")
                  local consumed_end = i
                  if loc_name then
                    local full_rhs, end_j = collect_balanced(i, loc_rhs)
                    if mutated_vars[loc_name] and not full_rhs:find("__LYN_JSX_", 1, true) then
                      register_state_name(loc_name, abs_line, "state")
                      analysis.states[#analysis.states + 1] = { name = loc_name, init_expr = full_rhs, line = abs_line }
                      analysis.rewritten_lines[i] = "  local " .. loc_name .. " = __pe:state(" .. string.format("%q", loc_name) .. ", " .. full_rhs .. ")"
                      for bl_i = i + 1, end_j do
                        analysis.blank_lines[bl_i] = true
                      end
                      consumed_end = end_j
                    else
                      local depends = false
                      for ident in full_rhs:gmatch("%f[%w_]([A-Za-z_][A-Za-z0-9_]*)%f[^%w_]") do
                        if analysis.state_map[ident] or analysis.derived[ident] then
                          depends = true
                          break
                        end
                      end
                      if depends and not full_rhs:find("__LYN_JSX_", 1, true) then
                        analysis.derived[loc_name] = full_rhs
                      else
                        analysis.props[loc_name] = true
                      end
                      consumed_end = end_j
                    end
                  end
                  -- 8. Reactive Page.title(...) / Page.head(...) / Page.redirect(...)
                  local p_method, p_arg = trimmed:match("^Page%.([a-z]+)%s*%((.*)%)$")
                  if p_method == "title" or p_method == "head" or p_method == "redirect" then
                    local dep = false
                    for ident in (p_arg or ""):gmatch("%f[%w_]([A-Za-z_][A-Za-z0-9_]*)%f[^%w_]") do
                      if analysis.state_map[ident] or analysis.derived[ident] then
                        dep = true; break
                      end
                    end
                    if dep then
                      analysis.page_effects[#analysis.page_effects + 1] = {
                        kind = p_method,
                        expr = p_arg,
                        line = abs_line,
                      }
                    end
                  end

                  for k_i = i, consumed_end do
                    depth = depth + line_depth_delta(blines[k_i])
                  end
                  i = consumed_end + 1
                end
              end
            end
          end
        end
      end
    else
      -- Inside nested block: reject state()/context()/live()/call() declarations
      if trimmed:match("^local%s+[A-Za-z_][A-Za-z0-9_]*%s*=%s*state%s*%(")
        or trimmed:match("^local%s+[A-Za-z_][A-Za-z0-9_]*%s*=%s*context%s*%(")
        or trimmed:match("^local%s+[A-Za-z_][A-Za-z0-9_]*%s*=%s*live%s*%(") then
        CompileError.raise("state(), context(), and live() must be declared at the top level of a component", src, fn_info.start_offset, path)
      end
      depth = depth + line_depth_delta(line)
      i = i + 1
    end
  end

  -- Check if any JSX node in this component has event handlers (makes component interactive even with 0 state)
  local function scan_jsx_for_interactivity(node)
    if not node or node.kind ~= "element" then return end
    for _, attr in ipairs(node.attrs or {}) do
      if attr.name == "permission" and attr.kind == "string" then
        analysis.permissions[#analysis.permissions + 1] = {
          key = attr.value,
          kind = node.is_component and "jsx_component" or "jsx_tag",
          tag = "<" .. node.tag .. " permission>",
          component = fn_info.name,
          line = CompileError.line_col(src, attr.offset),
        }
      end
      if attr.kind == "expr" then
        if attr.name:match("^on[A-Z]") then
          analysis.interactive = true
        end
        for pkey in (attr.expr.code or ""):gmatch("is_?[Aa]llowed%s*%(%s*['\"]([^'\"]+)['\"]%s*%)") do
          analysis.permissions[#analysis.permissions + 1] = {
            key = pkey,
            kind = "jsx_flow",
            component = fn_info.name,
            line = CompileError.line_col(src, attr.offset),
          }
        end
        for _, sub_node in pairs(attr.expr.jsx or {}) do
          scan_jsx_for_interactivity(sub_node)
        end
      end
    end
    for _, child in ipairs(node.children or {}) do
      if child.kind == "element" then
        scan_jsx_for_interactivity(child)
      elseif child.kind == "expr" then
        for pkey in (child.code or ""):gmatch("is_?[Aa]llowed%s*%(%s*['\"]([^'\"]+)['\"]%s*%)") do
          analysis.permissions[#analysis.permissions + 1] = {
            key = pkey,
            kind = "jsx_flow",
            component = fn_info.name,
            line = CompileError.line_col(src, child.offset),
          }
        end
        for _, sub_node in pairs(child.jsx or {}) do
          scan_jsx_for_interactivity(sub_node)
        end
      end
    end
  end

  for id in fn_info.body:gmatch("__LYN_JSX_(%d+)__") do
    scan_jsx_for_interactivity(jsx_nodes[tonumber(id)])
  end

  return analysis
end

return M
