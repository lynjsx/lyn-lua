-- Request & payload validator with 27 rules/modifiers, dot/wildcard paths,
-- regex-aware rule splitting, custom closures, DB unique/exists, and mass-assignment safety.
local ValidationError = require("lyn.validation.validation_error")
local str = require("lyn.util.str")
local json = require("lyn.util.json")

local M = {}

local function is_empty(v)
  if v == nil or json.is_null(v) then return true end
  if type(v) == "string" then return str.trim(v) == "" end
  if type(v) == "table" then return next(v) == nil end
  return false
end

-- Split rule string on `|` without splitting inside `regex:...`
local function split_rules(spec)
  if type(spec) == "table" then return spec end
  if type(spec) ~= "string" then return {} end
  local out = {}
  local i = 1
  local n = #spec
  while i <= n do
    local seg_start = i
    if spec:sub(i, i + 5) == "regex:" then
      local delim = spec:sub(i + 6, i + 6)
      if delim ~= "" and delim ~= "|" then
        local j = i + 7
        while j <= n do
          local ch = spec:sub(j, j)
          if ch == "\\" then
            j = j + 2
          elseif ch == delim then
            j = j + 1
            while j <= n and spec:sub(j, j):match("[A-Za-z]") do j = j + 1 end
            break
          else
            j = j + 1
          end
        end
        local pipe = spec:find("|", j, true)
        if pipe then
          out[#out + 1] = str.trim(spec:sub(seg_start, pipe - 1))
          i = pipe + 1
        else
          out[#out + 1] = str.trim(spec:sub(seg_start))
          break
        end
      else
        out[#out + 1] = str.trim(spec:sub(seg_start))
        break
      end
    else
      local pipe = spec:find("|", i, true)
      if pipe then
        local part = str.trim(spec:sub(seg_start, pipe - 1))
        if part ~= "" then out[#out + 1] = part end
        i = pipe + 1
      else
        local part = str.trim(spec:sub(seg_start))
        if part ~= "" then out[#out + 1] = part end
        break
      end
    end
  end
  return out
end

local function parse_rule(raw)
  if type(raw) == "function" then
    return "closure", raw
  end
  local s = tostring(raw)
  local colon = s:find(":", 1, true)
  if colon then
    return s:sub(1, colon - 1):lower(), s:sub(colon + 1)
  end
  return s:lower(), nil
end

local function get_path(data, path)
  local cur = data
  for seg in path:gmatch("[^%.]+") do
    if type(cur) ~= "table" then return nil, false end
    local key = tonumber(seg) or seg
    local v = cur[key]
    if v == nil and type(key) == "number" then v = cur[seg] end
    if v == nil then return nil, false end
    cur = v
  end
  return cur, true
end

local function set_path(target, path, val)
  local parts = str.split(path, ".")
  local cur = target
  for i = 1, #parts - 1 do
    local k = tonumber(parts[i]) or parts[i]
    if type(cur[k]) ~= "table" then cur[k] = {} end
    cur = cur[k]
  end
  local last = tonumber(parts[#parts]) or parts[#parts]
  cur[last] = val
end

local function expand_wildcards(data, pattern)
  if not pattern:find("*", 1, true) then
    return { pattern }
  end
  local parts = str.split(pattern, ".")
  local current = { { prefix = "", node = data } }
  for _, seg in ipairs(parts) do
    local next_list = {}
    for _, item in ipairs(current) do
      if seg == "*" then
        if type(item.node) == "table" then
          local keys = {}
          for k in pairs(item.node) do keys[#keys + 1] = k end
          table.sort(keys, function(a, b) return tostring(a) < tostring(b) end)
          for _, k in ipairs(keys) do
            local p = item.prefix == "" and tostring(k) or (item.prefix .. "." .. tostring(k))
            next_list[#next_list + 1] = { prefix = p, node = item.node[k] }
          end
        end
      else
        local p = item.prefix == "" and seg or (item.prefix .. "." .. seg)
        local key = tonumber(seg) or seg
        local child = type(item.node) == "table" and (item.node[key] ~= nil and item.node[key] or item.node[seg]) or nil
        next_list[#next_list + 1] = { prefix = p, node = child }
      end
    end
    current = next_list
  end
  local out = {}
  for _, item in ipairs(current) do out[#out + 1] = item.prefix end
  return out
end

local function is_valid_email(v)
  if type(v) ~= "string" or #v > 254 then return false end -- RFC 5321's limit; also bounds the pattern below
  local local_part, domain = v:match("^([^%s@]+)@([^%s@]+%.[^%s@]+)$")
  if not local_part or not domain then return false end
  if local_part:find("..", 1, true) or domain:find("..", 1, true) then return false end
  return true
end

local function is_valid_url(v)
  if type(v) ~= "string" or v:find("[%s%c]") then return false end
  local scheme, host = v:match("^([A-Za-z][A-Za-z0-9+%.%-]*)://([^%s/]+)")
  if not scheme or not host then return false end
  local low = scheme:lower()
  return low == "http" or low == "https"
end

local function is_valid_uuid(v)
  if type(v) ~= "string" then return false end
  return v:match("^%x%x%x%x%x%x%x%x%-%x%x%x%x%-%x%x%x%x%-%x%x%x%x%-%x%x%x%x%x%x%x%x%x%x%x%x$") ~= nil
end

local function is_valid_ip(v)
  if type(v) ~= "string" then return false end
  local a, b, c, d = v:match("^(%d+)%.(%d+)%.(%d+)%.(%d+)$")
  if a then
    a, b, c, d = tonumber(a), tonumber(b), tonumber(c), tonumber(d)
    return a <= 255 and b <= 255 and c <= 255 and d <= 255
  end
  -- IPv6 basic check
  if v:find(":", 1, true) and v:match("^[0-9A-Fa-f:]+$") then
    return v == "::" or v == "::1" or (#str.split(v, ":") >= 3 and #str.split(v, ":") <= 8)
  end
  return false
end

local function is_valid_date(v)
  if type(v) ~= "string" then return false end
  local y, m, d, rest = v:match("^(%d%d%d%d)%-(%d%d)%-(%d%d)(.*)$")
  if not y then return false end
  -- a date, or a date and time: nothing else may follow
  if rest ~= "" and not (#rest <= 40 and rest:find("^[T ]%d%d:%d%d[%d:.]*%s?[Z+-]?[%d:]*$")) then return false end
  y, m, d = tonumber(y), tonumber(m), tonumber(d)
  if m < 1 or m > 12 or d < 1 or d > 31 then return false end
  local days = { 31, 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31 }
  if (y % 4 == 0 and y % 100 ~= 0) or (y % 400 == 0) then days[2] = 29 end
  return d <= days[m]
end

local function is_numeric_val(v)
  return str.decimal(v) ~= nil and not (type(v) == "string" and v:find("%c")) -- ("12\n" would be stored as it is)
end

local function is_integer_val(v)
  if not is_numeric_val(v) then return false end
  local n = str.decimal(v)
  return math.floor(n) == n and (type(v) == "number" or tostring(v):match("^%s*[+-]?%d+%s*$") ~= nil)
end

local function is_boolean_val(v)
  if type(v) == "boolean" then return true end
  if type(v) == "number" then return v == 0 or v == 1 end
  if type(v) == "string" then
    local low = v:lower()
    return low == "true" or low == "false" or low == "1" or low == "0" or low == "yes" or low == "no" or low == "on" or low == "off"
  end
  return false
end

-- Longest value the regex rule looks at. Lua patterns backtrack: "[a-z]+\\d" on 80 KB of letters took 16 seconds.
local MAX_REGEX_INPUT = 4096

-- Convert simple regex `/pattern/flags` to Lua pattern for common cases
local function match_regex(value, param)
  if type(value) ~= "string" or #value > MAX_REGEX_INPUT then return false end
  local pat = param or ""
  local case_i = false
  local first = pat:sub(1, 1)
  if first == "/" or first == "#" or first == "~" then
    local last = pat:match(".*" .. "%" .. first .. "()")
    if last then
      local flags = pat:sub(last)
      pat = pat:sub(2, last - 2)
      if flags:find("i", 1, true) then case_i = true end
    end
  end
  -- Convert common PCRE shorthands to Lua patterns
  local lua_pat = pat
    :gsub("\\d", "%%d")
    :gsub("\\w", "%%w")
    :gsub("\\s", "%%s")
    :gsub("\\%.", "%%.")
    :gsub("\\%-", "%%-")
    :gsub("\\/", "/")
  local subj = case_i and value:lower() or value
  if case_i then lua_pat = lua_pat:lower() end
  local ok, matched = pcall(function() return subj:match(lua_pat) ~= nil end)
  return ok and matched
end

local function measure_size(v, is_num_rule)
  if is_num_rule and is_numeric_val(v) then return str.decimal(v) end
  if type(v) == "number" then return v end
  if type(v) == "string" then return str.utf8_len(v) end -- characters (code points), as PHP's mb_strlen counts
  if type(v) == "table" then
    local n = 0
    for _ in pairs(v) do n = n + 1 end
    return n
  end
  return 0
end

local function custom_msg(messages, field, rule_name, default_msg)
  if type(messages) == "table" then
    if messages[field .. "." .. rule_name] then return messages[field .. "." .. rule_name] end
    if messages[rule_name] then return messages[rule_name] end
  end
  return default_msg
end

-- Every rule the checker understands (H-23): anything else is a programming error, not a silent pass.
M.KNOWN_RULES = {}
for _, r in ipairs({
  "alpha", "alpha_num", "array", "between", "bool", "boolean", "closure", "confirmed", "date", "different", "email",
  "exists", "float", "in", "int", "integer", "ip", "max", "min", "not_in", "numeric", "regex", "required", "same",
  "slug", "string", "unique", "url", "uuid", "nullable", "sometimes",
}) do M.KNOWN_RULES[r] = true end

local function check_rule_spec(name, param, pattern)
  if not M.KNOWN_RULES[name] then
    error("Unknown validation rule '" .. tostring(name) .. "' for field '" .. tostring(pattern) .. "'", 0)
  end
  if name == "min" or name == "max" then
    if not tonumber(param) then
      error("Validation rule '" .. name .. "' for field '" .. tostring(pattern) .. "' needs a number, got '"
        .. tostring(param) .. "'", 0)
    end
  elseif name == "between" then
    local parts = str.split(param or "", ",")
    if not tonumber(parts[1]) or not tonumber(parts[2]) then
      error("Validation rule 'between' for field '" .. tostring(pattern) .. "' needs two numbers, got '"
        .. tostring(param) .. "'", 0)
    end
  end
end

function M.check(data, rules, messages)
  data = type(data) == "table" and data or {}
  rules = rules or {}
  messages = messages or {}
  local errors = {}
  local validated = {}

  local function add_err(field, rule_name, default_msg)
    errors[field] = errors[field] or {}
    errors[field][#errors[field] + 1] = custom_msg(messages, field, rule_name, default_msg)
  end

  for pattern, spec in pairs(rules) do
    local fields = expand_wildcards(data, pattern)
    local raw_rules = split_rules(spec)

    -- Parse modifiers once
    local parsed = {}
    local is_nullable = false
    local is_sometimes = false
    local is_required = false
    local has_numeric_rule = false
    for _, rr in ipairs(raw_rules) do
      local name, param = parse_rule(rr)
      check_rule_spec(name, param, pattern)
      if name == "nullable" then is_nullable = true
      elseif name == "sometimes" then is_sometimes = true
      elseif name == "required" then is_required = true; parsed[#parsed + 1] = { name, param }
      else
        if name == "int" or name == "integer" or name == "float" or name == "numeric" then
          has_numeric_rule = true
        end
        parsed[#parsed + 1] = { name, param }
      end
    end

    for _, field in ipairs(fields) do
      local val, present = get_path(data, field)
      if json.is_null(val) then val = nil end

      if is_sometimes and not present then
        -- Skip completely when omitted
      elseif is_nullable and (val == nil or val == "") then
        if present then set_path(validated, field, nil) end
      else
        local field_ok = true
        local failed_required = false
        for _, pr in ipairs(parsed) do
          local rname, rparam = pr[1], pr[2]
          if rname == "required" then
            if is_empty(val) then
              add_err(field, "required", "The " .. field .. " field is required.")
              field_ok = false
              failed_required = true
              break
            end
          elseif not is_required and (val == nil or val == "") then
            -- Optional empty value passes remaining format rules
          elseif rname == "closure" then
            local err_msg = nil
            local fail = function(msg) err_msg = msg or ("The " .. field .. " field is invalid.") end
            local ret = rparam(val, fail, data, field)
            if err_msg then
              add_err(field, "custom", err_msg)
              field_ok = false
            elseif ret == false then
              add_err(field, "custom", "The " .. field .. " field is invalid.")
              field_ok = false
            elseif type(ret) == "string" then
              add_err(field, "custom", ret)
              field_ok = false
            end
          elseif rname == "string" then
            if type(val) ~= "string" then
              add_err(field, "string", "The " .. field .. " field must be a string.")
              field_ok = false
            end
          elseif rname == "int" or rname == "integer" then
            if not is_integer_val(val) then
              add_err(field, rname, "The " .. field .. " field must be an integer.")
              field_ok = false
            end
          elseif rname == "float" or rname == "numeric" then
            if not is_numeric_val(val) then
              add_err(field, rname, "The " .. field .. " field must be numeric.")
              field_ok = false
            end
          elseif rname == "bool" or rname == "boolean" then
            if not is_boolean_val(val) then
              add_err(field, rname, "The " .. field .. " field must be a boolean.")
              field_ok = false
            end
          elseif rname == "array" then
            if type(val) ~= "table" then
              add_err(field, "array", "The " .. field .. " field must be an array.")
              field_ok = false
            end
          elseif rname == "email" then
            if not is_valid_email(val) then
              add_err(field, "email", "The " .. field .. " field must be a valid email address.")
              field_ok = false
            end
          elseif rname == "url" then
            if not is_valid_url(val) then
              add_err(field, "url", "The " .. field .. " field must be a valid HTTP(S) URL.")
              field_ok = false
            end
          elseif rname == "uuid" then
            if not is_valid_uuid(val) then
              add_err(field, "uuid", "The " .. field .. " field must be a valid UUID.")
              field_ok = false
            end
          elseif rname == "ip" then
            if not is_valid_ip(val) then
              add_err(field, "ip", "The " .. field .. " field must be a valid IP address.")
              field_ok = false
            end
          elseif rname == "alpha" then
            if type(val) ~= "string" or not val:match("^[A-Za-z]+$") then
              add_err(field, "alpha", "The " .. field .. " field may only contain letters.")
              field_ok = false
            end
          elseif rname == "alpha_num" then
            if type(val) ~= "string" or not val:match("^[A-Za-z0-9]+$") then
              add_err(field, "alpha_num", "The " .. field .. " field may only contain letters and numbers.")
              field_ok = false
            end
          elseif rname == "slug" then
            if type(val) ~= "string" or not val:match("^[a-z0-9][a-z0-9%-]*$") or val:find("--", 1, true) or val:sub(-1) == "-" then
              add_err(field, "slug", "The " .. field .. " field must be a valid slug.")
              field_ok = false
            end
          elseif rname == "date" then
            if not is_valid_date(val) then
              add_err(field, "date", "The " .. field .. " field must be a valid YYYY-MM-DD date.")
              field_ok = false
            end
          elseif rname == "regex" then
            if not match_regex(val, rparam) then
              add_err(field, "regex", "The " .. field .. " field format is invalid.")
              field_ok = false
            end
          elseif rname == "min" then
            local limit = tonumber(rparam) or 0
            if measure_size(val, has_numeric_rule) < limit then
              add_err(field, "min", "The " .. field .. " field must be at least " .. tostring(limit) .. ".")
              field_ok = false
            end
          elseif rname == "max" then
            local limit = tonumber(rparam) or 0
            if measure_size(val, has_numeric_rule) > limit then
              add_err(field, "max", "The " .. field .. " field may not exceed " .. tostring(limit) .. ".")
              field_ok = false
            end
          elseif rname == "between" then
            local parts = str.split(rparam or "", ",")
            local lo, hi = tonumber(parts[1]) or 0, tonumber(parts[2]) or 0
            local sz = measure_size(val, has_numeric_rule)
            if sz < lo or sz > hi then
              add_err(field, "between", "The " .. field .. " field must be between " .. lo .. " and " .. hi .. ".")
              field_ok = false
            end
          elseif rname == "in" then
            local allowed = str.split(rparam or "", ",")
            local found = false
            for _, a in ipairs(allowed) do
              if tostring(val) == a then found = true; break end
            end
            if not found then
              add_err(field, "in", "The selected " .. field .. " is invalid.")
              field_ok = false
            end
          elseif rname == "not_in" then
            local banned = str.split(rparam or "", ",")
            for _, b in ipairs(banned) do
              if tostring(val) == b then
                add_err(field, "not_in", "The selected " .. field .. " is not allowed.")
                field_ok = false
                break
              end
            end
          elseif rname == "confirmed" then
            local conf = get_path(data, field .. "_confirmation")
            if val ~= conf then
              add_err(field, "confirmed", "The " .. field .. " confirmation does not match.")
              field_ok = false
            end
          elseif rname == "same" then
            local other = get_path(data, rparam or "")
            if val ~= other then
              add_err(field, "same", "The " .. field .. " and " .. tostring(rparam) .. " must match.")
              field_ok = false
            end
          elseif rname == "different" then
            local other = get_path(data, rparam or "")
            if val == other then
              add_err(field, "different", "The " .. field .. " and " .. tostring(rparam) .. " must be different.")
              field_ok = false
            end
          elseif rname == "unique" or rname == "exists" then
            local parts = str.split(rparam or "", ",")
            local tbl = parts[1]
            local col = (parts[2] and parts[2] ~= "") and parts[2] or field
            local except_id = parts[3]
            local id_col = parts[4] or "id"
            local Db = require("lyn.db.db")
            local q = Db.table(tbl):where(col, val)
            if rname == "unique" and except_id and except_id ~= "" then
              q = q:where(id_col, "!=", except_id)
            end
            local exists = q:exists()
            if rname == "unique" and exists then
              add_err(field, "unique", "The " .. field .. " has already been taken.")
              field_ok = false
            elseif rname == "exists" and not exists then
              add_err(field, "exists", "The selected " .. field .. " does not exist.")
              field_ok = false
            end
          end
        end
        if field_ok and not failed_required and present then
          set_path(validated, field, val)
        end
      end
    end
  end

  if next(errors) ~= nil then
    return false, errors
  end
  return true, validated
end

function M.validate(data, rules, messages)
  local ok, res = M.check(data, rules, messages)
  if not ok then
    ValidationError.raise(res)
  end
  return res
end

return M
