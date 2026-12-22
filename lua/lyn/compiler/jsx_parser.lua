-- JSX-in-Lua parser & extractor.
-- Extracts JSX elements/fragments from .lynl source into AST nodes and replaces them with
-- /*__LYN_JSX_{id}__*/ placeholders while preserving exact line counts and source offsets.
local BodyParser = require("lyn.compiler.body_parser")
local CompileError = require("lyn.compiler.compile_error")
local str = require("lyn.util.str")

local M = {}

M.VOID_TAGS = {
  area = true, base = true, br = true, col = true, embed = true, hr = true,
  img = true, input = true, link = true, meta = true, param = true,
  source = true, track = true, wbr = true,
}

M.RAW_TEXT_TAGS = {
  style = true, script = true,
}

local EXPR_START_KEYWORDS = {
  ["return"] = true, ["and"] = true, ["or"] = true, ["not"] = true,
  ["then"] = true, ["else"] = true, ["elseif"] = true, ["do"] = true,
  ["in"] = true, ["local"] = true,
}

local EXPR_START_PUNCT = {
  ["="] = true, ["("] = true, ["["] = true, ["{"] = true,
  [","] = true, [";"] = true, ["?"] = true, [":"] = true,
  ["=>"] = true, [".."] = true, [""] = true,
}

-- Normalize multiline JSX text just like Lyn PHP (JsxParser::normalizeJsxText)
function M.normalize_jsx_text(raw)
  if not raw:find("\n", 1, true) then
    return raw
  end
  local lines = str.split(raw:gsub("\r\n", "\n"):gsub("\r", "\n"), "\n")
  local out = {}
  local n = #lines
  for i = 1, n do
    local line = lines[i]
    if i > 1 then line = line:gsub("^[ \t]+", "") end
    if i < n then line = line:gsub("[ \t]+$", "") end
    if line ~= "" then
      out[#out + 1] = line
    end
  end
  return table.concat(out, " ")
end

-- Check if a Lua expression inside {...} contains only whitespace and comments
local function is_empty_or_comment_expr(expr)
  local i = 1
  local len = #expr
  while i <= len do
    local ch = expr:sub(i, i)
    if ch == " " or ch == "\t" or ch == "\r" or ch == "\n" then
      i = i + 1
    elseif expr:sub(i, i + 1) == "/*" then
      local close = expr:find("*/", i + 2, true)
      if not close then return false end
      i = close + 2
    elseif expr:sub(i, i + 1) == "--" then
      local eq = expr:match("^%-%-%[(=*)%[", i)
      if eq then
        local close = expr:find("]" .. eq .. "]", i + 4 + #eq, true)
        if not close then return false end
        i = close + 2 + #eq
      else
        local nl = expr:find("\n", i + 2, true)
        if not nl then return true end
        i = nl + 1
      end
    else
      return false
    end
  end
  return true
end

-- Advance past a Lua long bracket string/comment starting at '['
local function scan_long_bracket(src, pos)
  local eq = src:match("^%[(=*)%[", pos)
  if not eq then return nil end
  local close_pat = "]" .. eq .. "]"
  local close = src:find(close_pat, pos + 2 + #eq, true)
  if not close then return #src + 1 end
  return close + #close_pat
end

-- Advance past a quoted string (' or ")
local function scan_quoted_string(src, pos)
  local q = src:sub(pos, pos)
  local i = pos + 1
  local len = #src
  while i <= len do
    local ch = src:sub(i, i)
    if ch == "\\" then
      i = i + 2
    elseif ch == q then
      return i + 1
    else
      i = i + 1
    end
  end
  return len + 1
end

local function looks_like_jsx_start(src, pos)
  local nxt = src:sub(pos + 1, pos + 1)
  if nxt == ">" then
    return true -- fragment <>
  end
  if not nxt:match("[A-Za-z_]") then
    return false
  end
  local _, e = src:find("^[A-Za-z_][A-Za-z0-9_%-%.]*", pos + 1)
  if not e then return false end
  local after = src:sub(e + 1, e + 1)
  return after == "" or after == " " or after == "\t" or after == "\r" or after == "\n" or after == ">" or after == "/"
end

-- Read a braced { ... } expression inside JSX, recursively extracting any nested JSX inside it!
local function create_extractor(src, path)
  local len = #src
  local nodes = {}
  local next_id = 0

  local parse_jsx_element
  local extract_segment

  local function read_braced_expr(start_brace)
    -- start_brace points to '{'
    local i = start_brace + 1
    local depth = 1
    while i <= len and depth > 0 do
      local ch = src:sub(i, i)
      if ch == "'" or ch == '"' then
        i = scan_quoted_string(src, i)
      elseif ch == "-" and src:sub(i, i + 1) == "--" then
        local lb = scan_long_bracket(src, i + 2)
        if lb then
          i = lb
        else
          local nl = src:find("\n", i + 2, true)
          i = nl and (nl + 1) or (len + 1)
        end
      elseif ch == "/" and src:sub(i, i + 1) == "/*" then
        local close = src:find("*/", i + 2, true)
        if not close then
          CompileError.raise("Unterminated JSX comment", src, i, path)
        end
        i = close + 2
      elseif ch == "[" and src:match("^%[=*%[", i) then
        i = scan_long_bracket(src, i)
      elseif ch == "{" then
        depth = depth + 1
        i = i + 1
      elseif ch == "}" then
        depth = depth - 1
        if depth == 0 then
          local raw_expr = src:sub(start_brace + 1, i - 1)
          return raw_expr, start_brace + 1, i + 1
        end
        i = i + 1
      else
        i = i + 1
      end
    end
    CompileError.raise("Unterminated '{' expression in JSX", src, start_brace, path)
  end

  -- {name -- a comment after it
  --  }: what follows the code where it is put would be in the comment
  local function without_last_comment(code)
    if not code:find("--", 1, true) then return code end
    local tokens = BodyParser.lex(code)
    local last = tokens[#tokens - 1] -- (after it: the end)
    return last and code:sub(1, last.e) or code
  end

  local function parse_expr_with_nested_jsx(raw_expr, base_offset)
    if is_empty_or_comment_expr(raw_expr) then
      return { kind = "comment", code = "", offset = base_offset, jsx = {} }
    end
    local sub_code, sub_nodes = extract_segment(raw_expr, base_offset)
    return {
      kind = "expr",
      code = str.trim(without_last_comment(sub_code)),
      raw_code = sub_code,
      offset = base_offset,
      jsx = sub_nodes,
    }
  end

  parse_jsx_element = function(start_pos)
    local i = start_pos + 1 -- after '<'
    local is_fragment = false
    local tag = ""
    local attrs = {}
    local seen_attrs = {}
    local self_closing = false

    if src:sub(i, i) == ">" then
      is_fragment = true
      i = i + 1
    else
      local ts, te = src:find("^[A-Za-z_][A-Za-z0-9_%-%.]*", i)
      if not ts then
        CompileError.raise("Expected JSX tag name", src, i, path)
      end
      tag = src:sub(ts, te)
      i = te + 1

      local is_component = tag:sub(1, 1):match("[A-Z]") ~= nil

      -- Parse attributes
      while true do
        local _, ws_end = src:find("^[ \t\r\n]+", i)
        if ws_end then i = ws_end + 1 end
        if i > len then
          CompileError.raise("Unterminated opening tag <" .. tag .. ">", src, start_pos, path)
        end
        local ch = src:sub(i, i)
        if ch == ">" then
          i = i + 1
          break
        elseif ch == "/" and src:sub(i + 1, i + 1) == ">" then
          self_closing = true
          i = i + 2
          break
        elseif ch == "{" then
          -- Spread attribute check
          local raw_expr = read_braced_expr(i)
          if str.trim(raw_expr):sub(1, 3) == "..." then
            CompileError.raise("JSX spread attributes ({...props}) are not supported", src, i, path)
          end
          CompileError.raise("Unexpected '{' in JSX opening tag <" .. tag .. ">", src, i, path)
        else
          local as, ae = src:find("^[A-Za-z_][A-Za-z0-9_:%-%.]*", i)
          if not as then
            CompileError.raise("Invalid attribute name in <" .. tag .. ">", src, i, path)
          end
          local attr_name = src:sub(as, ae)
          local attr_offset = as
          local norm_key = is_component and attr_name or attr_name:lower()
          if seen_attrs[norm_key] then
            CompileError.raise("Duplicate attribute '" .. attr_name .. "' on <" .. tag .. ">", src, attr_offset, path)
          end
          seen_attrs[norm_key] = true
          i = ae + 1

          local _, w2 = src:find("^[ \t\r\n]+", i)
          if w2 then i = w2 + 1 end

          if src:sub(i, i) == "=" then
            i = i + 1
            local _, w3 = src:find("^[ \t\r\n]+", i)
            if w3 then i = w3 + 1 end
            local vch = src:sub(i, i)
            if vch == '"' or vch == "'" then
              local vend = src:find(vch, i + 1, true)
              if not vend then
                CompileError.raise("Unterminated string attribute '" .. attr_name .. "'", src, i, path)
              end
              if not is_component then
                local lower = attr_name:lower()
                if lower == "srcdoc" or (lower:sub(1, 2) == "on" and #attr_name > 2) then
                  CompileError.raise("String event/srcdoc attribute '" .. attr_name .. "' is disallowed — use a Lua function expression", src, attr_offset, path)
                end
              end
              local val_str = str.decode_html_entities(src:sub(i + 1, vend - 1))
              attrs[#attrs + 1] = {
                name = attr_name,
                kind = "string",
                value = val_str,
                offset = attr_offset,
              }
              i = vend + 1
            elseif vch == "{" then
              local raw_expr, expr_off, next_i = read_braced_expr(i)
              local parsed = parse_expr_with_nested_jsx(raw_expr, expr_off)
              if parsed.kind == "comment" or parsed.code == "" then
                CompileError.raise("Empty expression in attribute '" .. attr_name .. "'", src, i, path)
              end
              -- Security checks on HTML elements matching phpeir
              if not is_component then
                local lower = attr_name:lower()
                if lower == "srcdoc" then
                  CompileError.raise("Dynamic 'srcdoc' attribute is disallowed on HTML elements", src, attr_offset, path)
                end
                if lower:sub(1, 2) == "on" and #attr_name > 2 and not attr_name:match("^on[A-Z]") then
                  CompileError.raise("HTML event attributes must use camelCase (e.g. onClick={...}), not '" .. attr_name .. "'", src, attr_offset, path)
                end
              end
              attrs[#attrs + 1] = {
                name = attr_name,
                kind = "expr",
                expr = parsed,
                offset = attr_offset,
              }
              i = next_i
            else
              CompileError.raise("Expected quoted string or '{...}' for attribute '" .. attr_name .. "'", src, i, path)
            end
          else
            attrs[#attrs + 1] = {
              name = attr_name,
              kind = "bool",
              value = true,
              offset = attr_offset,
            }
          end
        end
      end
    end

    local is_void = not is_fragment and M.VOID_TAGS[tag:lower()] == true
    local is_raw_text = not is_fragment and M.RAW_TEXT_TAGS[tag:lower()] == true
    local children = {}

    if not self_closing and not is_void then
      local text_buf = {}
      local text_start = i
      local function flush_text()
        if #text_buf > 0 then
          local raw_txt = table.concat(text_buf)
          text_buf = {}
          local norm = is_raw_text and raw_txt or M.normalize_jsx_text(raw_txt)
          if norm ~= "" then
            children[#children + 1] = {
              kind = "text",
              value = is_raw_text and norm or str.decode_html_entities(norm),
              offset = text_start,
            }
          end
        end
      end

      while i <= len do
        local ch = src:sub(i, i)
        if ch == "<" then
          if src:sub(i + 1, i + 1) == "/" then
            local close_pos = i + 2
            local _, ws_e = src:find("^[ \t\r\n]+", close_pos)
            if ws_e then close_pos = ws_e + 1 end
            if is_fragment then
              if src:sub(close_pos, close_pos) == ">" then
                flush_text()
                i = close_pos + 1
                break
              else
                CompileError.raise("Expected closing fragment '</>'", src, i, path)
              end
            else
              local cs, ce = src:find("^[A-Za-z_][A-Za-z0-9_%-%.]*", close_pos)
              local close_tag = cs and src:sub(cs, ce) or ""
              local after_tag = ce and (ce + 1) or close_pos
              local _, ws2 = src:find("^[ \t\r\n]+", after_tag)
              if ws2 then after_tag = ws2 + 1 end
              if is_raw_text and close_tag:lower() ~= tag:lower() then
                -- Inside <style>/<script>, non-matching </other> is literal text
                if #text_buf == 0 then text_start = i end
                text_buf[#text_buf + 1] = ch
                i = i + 1
              else
                if close_tag ~= tag or src:sub(after_tag, after_tag) ~= ">" then
                  CompileError.raise("Mismatched closing tag '</" .. close_tag .. ">', expected '</" .. tag .. ">'", src, i, path)
                end
                flush_text()
                i = after_tag + 1
                break
              end
            end
          elseif is_raw_text then
            if #text_buf == 0 then text_start = i end
            text_buf[#text_buf + 1] = ch
            i = i + 1
          else
            flush_text()
            local child_node, next_i = parse_jsx_element(i)
            children[#children + 1] = child_node
            i = next_i
          end
        elseif ch == "{" then
          flush_text()
          local raw_expr, expr_off, next_i = read_braced_expr(i)
          local parsed = parse_expr_with_nested_jsx(raw_expr, expr_off)
          if parsed.kind ~= "comment" then
            children[#children + 1] = parsed
          end
          i = next_i
        else
          if #text_buf == 0 then text_start = i end
          text_buf[#text_buf + 1] = ch
          i = i + 1
        end

        if i > len then
          local label = is_fragment and "<>" or ("<" .. tag .. ">")
          CompileError.raise("Unclosed JSX element " .. label, src, start_pos, path)
        end
      end
    end

    -- Disallow children when html={...} is set
    if not is_fragment then
      for _, a in ipairs(attrs) do
        if a.name:lower() == "html" and #children > 0 then
          CompileError.raise("<" .. tag .. " html={...}> cannot have children", src, a.offset, path)
        end
      end
    end

    local node = {
      kind = "element",
      is_fragment = is_fragment,
      tag = tag,
      is_component = (not is_fragment) and (tag:sub(1, 1):match("[A-Z]") ~= nil),
      attrs = attrs,
      children = children,
      self_closing = self_closing or is_void,
      start_offset = start_pos,
      end_offset = i - 1,
    }
    return node, i
  end

  extract_segment = function(segment, base_offset)
    local slen = #segment
    local out = {}
    local seg_nodes = {}
    local i = 1
    local last_tok = ""
    local last_tok_is_kw = false

    local function can_start_jsx()
      if last_tok_is_kw then
        return EXPR_START_KEYWORDS[last_tok] == true
      end
      return EXPR_START_PUNCT[last_tok] == true
    end

    while i <= slen do
      local ch = segment:sub(i, i)
      if ch == " " or ch == "\t" or ch == "\r" or ch == "\n" then
        local _, ws_end = segment:find("^[ \t\r\n]+", i)
        out[#out + 1] = segment:sub(i, ws_end)
        i = ws_end + 1
      elseif ch == "-" and segment:sub(i, i + 1) == "--" then
        local lb = scan_long_bracket(segment, i + 2)
        if lb then
          out[#out + 1] = segment:sub(i, lb - 1)
          i = lb
        else
          local nl = segment:find("\n", i + 2, true)
          local e = nl and (nl - 1) or slen
          out[#out + 1] = segment:sub(i, e)
          i = e + 1
        end
      elseif ch == "'" or ch == '"' then
        local nxt = scan_quoted_string(segment, i)
        out[#out + 1] = segment:sub(i, nxt - 1)
        last_tok = "STRING"
        last_tok_is_kw = false
        i = nxt
      elseif ch == "[" and segment:match("^%[=*%[", i) then
        local nxt = scan_long_bracket(segment, i)
        out[#out + 1] = segment:sub(i, nxt - 1)
        last_tok = "STRING"
        last_tok_is_kw = false
        i = nxt
      elseif ch == "<" and can_start_jsx() and looks_like_jsx_start(segment, i) then
        -- Parse against full `src` at absolute offset so offsets are always exact!
        local abs_pos = base_offset + i - 1
        local node, next_abs = parse_jsx_element(abs_pos)
        next_id = next_id + 1
        node.id = next_id
        nodes[next_id] = node
        seg_nodes[next_id] = node
        -- Preserve newline count in placeholder so Lua line numbers stay 1:1 with .lynl!
        local orig_slice = src:sub(abs_pos, next_abs - 1)
        local _, nl_count = orig_slice:gsub("\n", "\n")
        local placeholder = "__LYN_JSX_" .. next_id .. "__"
        if nl_count > 0 then
          placeholder = placeholder .. string.rep("\n", nl_count)
        end
        out[#out + 1] = placeholder
        last_tok = "JSX"
        last_tok_is_kw = false
        i = (next_abs - base_offset) + 1
      elseif ch:match("[A-Za-z_]") then
        local _, e = segment:find("^[A-Za-z_][A-Za-z0-9_]*", i)
        local word = segment:sub(i, e)
        out[#out + 1] = word
        last_tok = word
        last_tok_is_kw = true
        i = e + 1
      elseif ch:match("[0-9]") then
        local _, e = segment:find("^0[xX][0-9a-fA-F]+", i)
        if not e then _, e = segment:find("^[0-9]+%.?[0-9]*[eE]?[+-]?[0-9]*", i) end
        out[#out + 1] = segment:sub(i, e)
        last_tok = "NUMBER"
        last_tok_is_kw = false
        i = e + 1
      else
        local two = segment:sub(i, i + 1)
        if two == "=>" or two == ".." or two == "==" or two == "~=" or two == "<=" or two == ">=" or two == "//" then
          out[#out + 1] = two
          last_tok = two
          last_tok_is_kw = false
          i = i + 2
        else
          out[#out + 1] = ch
          last_tok = ch
          last_tok_is_kw = false
          i = i + 1
        end
      end
    end
    return table.concat(out), seg_nodes
  end

  local template, _ = extract_segment(src, 1)
  return template, nodes
end

function M.extract(src, path)
  return create_extractor(src, path)
end

return M
