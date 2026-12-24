-- Server-side HTML renderer matching Lyn\Runtime\Html & runtime/lyn.js semantics 1-for-1.
local RawHtml = require("lyn.runtime.raw_html")
local Handler = require("lyn.runtime.handler")
local str = require("lyn.util.str")

local M = {}

local VOID_TAGS = {
  area = true, base = true, br = true, col = true, embed = true, hr = true,
  img = true, input = true, link = true, meta = true, param = true,
  source = true, track = true, wbr = true,
}

local BOOL_ATTRS = {
  disabled = true, checked = true, selected = true, readonly = true, required = true,
  multiple = true, hidden = true, open = true, autofocus = true, novalidate = true,
}

local STRING_BOOLEANS = {
  draggable = true, spellcheck = true, contenteditable = true,
}

local URL_ATTRS = {
  href = true, ["xlink:href"] = true, src = true, action = true,
  formaction = true, poster = true, cite = true, srcset = true, data = true,
}

local IMAGE_ATTRS = {
  src = true, poster = true, srcset = true,
}

local SAFE_SCHEMES = {
  http = true, https = true, mailto = true, tel = true, sms = true, blob = true,
}

function M.escape(s)
  return str.escape_html(s)
end

function M.raw(html)
  return RawHtml.new(html)
end

function M.css_escape(val)
  return (tostring(val or ""):gsub("([\\;{}])", "\\%1"))
end

function M.safe_url(url, attr)
  url = tostring(url or "")
  attr = tostring(attr or ""):lower()
  if attr == "srcset" then
    for cand in url:gmatch("[^,]+") do
      local u = str.trim(cand):match("^([^%s]+)") or ""
      if M.safe_url(u, "src") ~= u then
        return "about:blank"
      end
    end
    return url
  end
  local bare = url:gsub("^[%z\1-\32]+", ""):gsub("[\t\n\r]", "")
  local scheme = bare:match("^([A-Za-z][A-Za-z0-9+%.%-]*):")
  if not scheme then
    return url
  end
  scheme = scheme:lower()
  if SAFE_SCHEMES[scheme] then
    return url
  end
  if scheme == "data" and IMAGE_ATTRS[attr] and bare:lower():match("^data:image/") then
    return url
  end
  return "about:blank"
end

function M.token_list(tbl)
  local out = {}
  -- Numeric array elements first
  local n = #tbl
  for i = 1, n do
    local v = tbl[i]
    if v and v ~= "" then
      out[#out + 1] = tostring(v)
    end
  end
  -- String keys whose value is truthy (sorted for deterministic SSR output)
  local skeys = {}
  for k in pairs(tbl) do
    if type(k) == "string" then
      skeys[#skeys + 1] = k
    end
  end
  table.sort(skeys)
  for _, k in ipairs(skeys) do
    if tbl[k] then
      out[#out + 1] = k
    end
  end
  return table.concat(out, " ")
end

-- An attribute name the renderer writes: no whitespace, quotes, "=", "<", ">", "/" or control characters, which would
-- start another attribute or close the tag. Names outside this set are dropped.
local function is_attr_name(name)
  return type(name) == "string" and name:find("^[%a_:@][%w_:@.%-]*$") ~= nil
end

function M.attribute(name, val)
  if not is_attr_name(name) then return "" end
  if name == "className" then name = "class"
  elseif name == "htmlFor" then name = "for" end
  local lower = name:lower()

  -- Never emit inline on* attributes or srcdoc from dynamic values
  if lower:sub(1, 2) == "on" or lower == "srcdoc" or lower == "permission" or lower == "key" then
    return ""
  end

  if BOOL_ATTRS[lower] then
    return val and (" " .. name) or ""
  end

  if type(val) == "boolean" and (STRING_BOOLEANS[lower] or lower:sub(1, 5) == "aria-") then
    return " " .. name .. '="' .. (val and "true" or "false") .. '"'
  end

  if lower == "style" then
    if type(val) == "table" then
      local keys = str.keys(val)
      table.sort(keys)
      local decls = {}
      for _, k in ipairs(keys) do
        local v = val[k]
        if v ~= nil and v ~= false then
          decls[#decls + 1] = M.css_escape(k) .. ":" .. M.css_escape(v)
        end
      end
      if #decls == 0 then return "" end
      return ' style="' .. M.escape(table.concat(decls, ";")) .. '"'
    elseif val == nil or val == false or val == "" then
      return ""
    else
      return ' style="' .. M.escape(val) .. '"'
    end
  end

  if lower == "class" then
    local cls
    if type(val) == "table" then
      cls = M.token_list(val)
    elseif val == nil or val == false then
      cls = ""
    else
      cls = tostring(val)
    end
    if cls == "" then return "" end
    return ' class="' .. M.escape(cls) .. '"'
  end

  if val == nil or val == false then
    return ""
  elseif val == true then
    return " " .. name
  else
    local s = type(val) == "table" and M.token_list(val) or tostring(val)
    if URL_ATTRS[lower] then
      s = M.safe_url(s, lower)
    end
    return " " .. name .. '="' .. M.escape(s) .. '"'
  end
end

function M.child(v)
  if v == nil or v == false or v == true then
    return ""
  end
  if RawHtml.is_raw(v) then
    return v.html
  end
  if type(v) == "table" then
    local parts = {}
    for i = 1, #v do
      parts[i] = M.child(v[i])
    end
    return table.concat(parts)
  end
  return M.escape(v)
end

function M.fragment(children)
  if type(children) ~= "table" then
    return RawHtml.new(M.child(children))
  end
  local parts = {}
  for i = 1, #children do
    parts[i] = M.child(children[i])
  end
  return RawHtml.new(table.concat(parts))
end

function M.handler_attr(h, dom_event)
  if Handler.is_handler(h) then
    return h:attr_entry(dom_event)
  end
  return nil
end

function M.join_handlers(list)
  local out = {}
  for _, item in ipairs(list or {}) do
    if type(item) == "string" and item ~= "" then
      out[#out + 1] = item
    end
  end
  return #out > 0 and table.concat(out, " ") or nil
end

local function apply_select_value(inner_html, selected_val)
  local match_set = {}
  if type(selected_val) == "table" then
    for _, v in ipairs(selected_val) do match_set[tostring(v)] = true end
  elseif selected_val ~= nil and selected_val ~= false then
    match_set[tostring(selected_val)] = true
  end
  return (inner_html:gsub("(<option%f[%s>])([^>]*)(>)(.-)(</option>)", function(open, attrs, gt, label, close)
    local clean_attrs = attrs:gsub("%s+selected%s*=%s*\"[^\"]*\"", ""):gsub("%s+selected%s*=%s*'[^']*'", ""):gsub("%s+selected%f[%s%z]", "")
    local opt_val = clean_attrs:match("value%s*=%s*\"([^\"]*)\"") or clean_attrs:match("value%s*=%s*'([^']*)'") or str.trim(label)
    if match_set[str.decode_html_entities(opt_val)] then
      clean_attrs = clean_attrs .. " selected"
    end
    return open .. clean_attrs .. gt .. label .. close
  end))
end

function M.element(tag, attrs, children)
  if type(tag) ~= "string" or not tag:find("^%a[%w:_.%-]*$") then
    error("Invalid element name: " .. tostring(tag):sub(1, 60), 2)
  end
  local lower = tag:lower()
  attrs = attrs or {}
  children = children or {}

  local raw_inner = nil
  local textarea_val = nil
  local select_val = nil

  -- Ordered attribute keys for clean deterministic HTML
  local attr_keys = {}
  for k in pairs(attrs) do
    if type(k) == "string" then attr_keys[#attr_keys + 1] = k end
  end
  table.sort(attr_keys)
  local attr_buf = {}

  for _, k in ipairs(attr_keys) do
    local v = attrs[k]
    local lk = k:lower()
    if lk == "html" then
      raw_inner = (v == nil or v == false) and "" or tostring(v)
      attr_buf[#attr_buf + 1] = " data-pe-html"
    elseif lower == "textarea" and lk == "value" then
      textarea_val = (v == nil or v == false) and "" or v == true and "1" or v -- (true as the browser writes it)
    elseif lower == "select" and lk == "value" then
      select_val = v
    else
      local rendered = M.attribute(k, v)
      if rendered ~= "" then
        attr_buf[#attr_buf + 1] = rendered
      end
    end
  end

  local attr_str = table.concat(attr_buf)
  if VOID_TAGS[lower] then
    return RawHtml.new("<" .. tag .. attr_str .. ">")
  end

  local inner
  if raw_inner ~= nil then
    inner = raw_inner
  elseif textarea_val ~= nil then
    inner = M.escape(textarea_val)
    if inner:find("^[\r\n]") then inner = "\n" .. inner end -- browsers leave out the first line break after <textarea>
  else
    local parts = {}
    for i = 1, #children do
      parts[i] = M.child(children[i])
    end
    inner = table.concat(parts)
    if lower == "style" then
      inner = inner:gsub("</[Ss][Tt][Yy][Ll][Ee]", "<\\/style")
    elseif lower == "select" and select_val ~= nil then
      inner = apply_select_value(inner, select_val)
    end
  end

  return RawHtml.new("<" .. tag .. attr_str .. ">" .. inner .. "</" .. tag .. ">")
end

return M
