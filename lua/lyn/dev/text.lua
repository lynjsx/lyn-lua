-- Texts of any origin and size, made fit for a JSON answer: valid UTF-8, and cut without half a character at the end.
local str = require("lyn.util.str")

local M = {}

-- At most `bytes` of a UTF-8 text, then … when there was more
function M.cut_bytes(text, bytes)
  if #text <= bytes then return text end
  while bytes > 0 and text:find("^[\128-\191]", bytes + 1) do bytes = bytes - 1 end -- in the middle of a character
  return text:sub(1, bytes) .. "…"
end

-- At most this many characters of a UTF-8 text, then … when there was more
function M.cut(text, characters)
  if #text <= characters then return text end
  local at = math.min(text:find("[\128-\255]") or #text, characters + 1) -- (what is before it has a byte each)
  for _ = at, characters do
    if at > #text then return text end
    at = text:match("^.[\128-\191]*()", at)
  end
  return at > #text and text or text:sub(1, at - 1) .. "…"
end

-- The start of a text: valid UTF-8, at most `bytes` of it, then … when there was more. Returns it, and whether
-- something of it is missing. The rest is never looked at, so a mail of many megabytes costs no more memory than what is
-- kept of it.
function M.start(text, bytes)
  local start = str.utf8_sanitize(text:sub(1, bytes + 4)) -- (4: a character that is cut there is behind the limit)
  return M.cut_bytes(start, bytes), #text > bytes or #start > bytes
end

-- A short text: at most 1,000 characters
M.SHORT = 1000
function M.short(text)
  return M.cut((M.start(tostring(text), 4 * M.SHORT)), M.SHORT) -- (a character has 4 bytes at most)
end

return M
