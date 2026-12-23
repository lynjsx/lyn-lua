-- Tells which columns the ? of a statement belong to: those a value is stored in or compared with. The profiler hides
-- the values of sensitive ones. It reads the statement's words, not its grammar: where it can't tell, it says so
-- (UNKNOWN), and the value is treated as one that could be a secret.
local M = {}

-- Stands for a column whose name the statement doesn't tell, as in INSERT INTO users VALUES (?, ?)
M.UNKNOWN = "?"

local LONGEST = 200000 -- longer statements aren't read: a request must not wait for its profile
local DEEPEST = 500    -- nor are those with more brackets in one another
local MOST = 20        -- more names than this for one value tell nothing
local STEPS = 1000000  -- a statement can be written so that it takes for ever

-- Words that aren't columns, and what they do: "end" an expression, "compare" as = does, or nothing
local WORDS = {}
for does, words in pairs({
  ["end"] = "AND OR WHERE SET ON HAVING SELECT FROM LIMIT OFFSET FETCH BY RETURNING UNION UPDATE USING VALUES WHEN THEN ELSE JOIN",
  compare = "LIKE ILIKE IN BETWEEN IS REGEXP RLIKE GLOB MATCH SIMILAR",
  nothing = "NOT NULL ALL ANY SOME DISTINCT AS TO BINARY TRUE FALSE DEFAULT ESCAPE COLLATE",
}) do
  for word in words:gmatch("%a+") do WORDS[word] = does end
end

-- The words between INSERT and the table
local BEFORE_TABLE = {}
for word in ("OR REPLACE IGNORE ROLLBACK ABORT FAIL LOW_PRIORITY HIGH_PRIORITY DELAYED INTO"):gmatch("[%a_]+") do BEFORE_TABLE[word] = true end

local function contains(list, name)
  for _, one in ipairs(list) do if one == name then return true end end
  return false
end

local Reader = {}
Reader.__index = Reader

-- ---------------------------------------------------------------------------------------------------------------
-- The statement's words and signs
-- ---------------------------------------------------------------------------------------------------------------

-- Where the quoted part that opens at `at` ends; with `escapes`, \' doesn't end it
local function quoted_end(sql, at, quote, escapes)
  local i = at + 1
  while true do
    i = sql:find(escapes and "['\\]" or quote, i, not escapes)
    if not i then return nil end
    if escapes and sql:byte(i) == 92 then
      i = i + 2
    elseif sql:sub(i + 1, i + 1) == quote then
      i = i + 2 -- a doubled quote stands for one
    else
      return i
    end
  end
end

-- What is at `at`: its kind, where it ends, and its text when that isn't what is written there
local function token_at(sql, at, escapes)
  local c = sql:sub(at, at)
  local stop = select(2, sql:find("^%s+", at))
  if stop then return "skip", stop end
  local two = sql:sub(at, at + 1)
  if two == "--" then return "skip", (sql:find("\n", at, true) or #sql + 1) - 1 end
  if two == "/*" then return "skip", select(2, sql:find("*/", at + 2, true)) or #sql end
  if c == "'" then
    stop = quoted_end(sql, at, "'", escapes)
    if stop then return "text", stop end
  elseif c == '"' or c == "`" then
    stop = quoted_end(sql, at, c)
    if stop then return "quoted", stop, (sql:sub(at + 1, stop - 1):gsub(c .. c, c)) end
  elseif c == "[" then
    stop = sql:find("]", at, true)
    local name = stop and stop - at <= 513 and sql:sub(at + 1, stop - 1)
    if name and name ~= "" and not name:find("[?:']") then return "quoted", stop, name end
  elseif c == "$" then
    local tag = sql:match("^%$[%a_]?[%w_]*%$", at)
    stop = tag and select(2, sql:find(tag, at + #tag, true))
    if stop then return "text", stop end
  elseif c == "?" then
    if two == "??" then return "rest", at + 1 end -- (an operator of PostgreSQL)
    return "mark", at
  end
  stop = select(2, sql:find("^[%a_\128-\255][%w_$#\128-\255]*", at))
  if stop then return "word", stop end
  stop = select(2, sql:find("^<=>", at)) or select(2, sql:find("^[<>!:]=", at)) or select(2, sql:find("^<>", at))
    or select(2, sql:find("^[=<>]", at))
  if stop then return "compare", stop end
  return "rest", select(2, sql:find("^%d[%w_.]*", at)) or at
end

-- Whether token i is this word or sign (not in quotes)
function Reader:is(i, text)
  local kind = self.kinds[i]
  return kind ~= nil and kind ~= "quoted" and kind ~= "text" and self.texts[i]:upper() == text
end

-- ---------------------------------------------------------------------------------------------------------------
-- What each ? belongs to
-- ---------------------------------------------------------------------------------------------------------------

-- An open bracket. outer: the column that the whole bracket belongs to. column: the one its current expression does.
-- last: the last name in it. waiting: the ? of this expression that nothing is known of yet (? = token). list: in a row
-- of values, the columns they go to. is: what opened it, "(", "[" or "CASE". called: it holds what a function is given.
-- names: all names in it (seen: as a set); places: the last name of each of its parts; earlier: what still waits in the
-- parts before this one. row: what `(a, b) =` compares with, by place.
-- A column may also be a list of names, when it isn't sure which of them it is.
function Reader:push(outer, is, list)
  if #self.open > DEEPEST then error("too many open brackets", 0) end
  if list then outer = list[1] or M.UNKNOWN end
  self.open[#self.open + 1] = { outer = outer, waiting = {}, list = list, item = 1, is = is or "(",
    names = {}, seen = {}, places = {}, place = 1, earlier = {} }
end

function Reader:top() return self.open[#self.open] end

function Reader:pop()
  if #self.open == 1 then return end
  local closed = table.remove(self.open)
  local top = self:top()
  top.last = closed.last or top.last -- LOWER(token) = ?
  if closed.query then return end
  if #closed.names > 0 then
    if closed.place > 1 then
      top.last = closed.names -- COALESCE(token, '') = ?
      top.tuple = not closed.called and closed.places or nil -- (id, token) = (?, ?)
    end
    self:belongs(top, closed.names)
    for _, name in ipairs(closed.names) do self:name(top, name) end
  end
  for _, still in ipairs({ closed.earlier, closed.waiting }) do -- (?, ?) = (id, token)
    for _, n in ipairs(still) do top.waiting[#top.waiting + 1] = n end
  end
end

-- Notes a name that a bracket holds. Of a great many, not all: the rest is UNKNOWN
function Reader:name(bracket, name)
  bracket.places[bracket.place] = name
  if #bracket.names == MOST then name = M.UNKNOWN end
  if bracket.seen[name] or #bracket.names > MOST then return end
  bracket.seen[name] = true
  bracket.names[#bracket.names + 1] = name
end

-- What waits in a bracket belongs to these names, too. One that has a great many waits no longer
function Reader:belongs(bracket, names)
  local waiting = {}
  self.steps = self.steps + #bracket.waiting * #names
  if self.steps > STEPS then error("too much to look at", 0) end
  for _, n in ipairs(bracket.waiting) do
    local columns = self.found[n]
    for _, name in ipairs(names) do
      if #columns == MOST then name = M.UNKNOWN end
      if #columns <= MOST and not contains(columns, name) then columns[#columns + 1] = name end
    end
    if #columns <= MOST then waiting[#waiting + 1] = n end
  end
  bracket.waiting = waiting
end

-- The bracket at token i opens: (, or [ of an array
function Reader:bracket(i)
  local top, before = self:top(), self.kinds[i - 1]
  local called = before == "quoted" or before == "word" and not WORDS[self.texts[i - 1]:upper()]
  local row = not called and top.row or nil
  local rows = self:is(i + 1, "(") -- (a, b) IN ((?, ?), (?, ?))
  self:push(top.column or top.outer, self.texts[i], row and not rows and row or nil)
  local opened = self:top()
  opened.called, opened.exact, opened.row = called, opened.list ~= nil, rows and row or nil
end

function Reader:end_of_expression(is_next)
  local top = self:top()
  if is_next then for _, n in ipairs(top.waiting) do top.earlier[#top.earlier + 1] = n end end
  top.column, top.last, top.waiting, top.between, top.tuple = nil, nil, {}, false, nil
  if is_next then top.place = top.place + 1 else top.row = nil end
  if is_next and top.list then
    top.item = top.item + 1
    top.outer = top.list[top.item] or M.UNKNOWN
  end
end

function Reader:placeholder()
  local columns, seen = {}, {}
  local add
  function add(name)
    if type(name) == "table" then
      for _, one in ipairs(name) do add(one) end
    elseif name and not seen[name] then
      seen[name] = true
      columns[#columns + 1] = name
    end
  end
  for _, bracket in ipairs(self.open) do
    if bracket.exact then columns, seen = {}, {} end -- (its place tells which one it is)
    add(bracket.outer)
    add(bracket.column)
  end
  self.found[#self.found + 1] = columns
  if #columns == 0 then
    local waiting = self:top().waiting
    waiting[#waiting + 1] = #self.found
    -- INSERT INTO t (a, token) WITH u AS (SELECT ?) SELECT ...: it may come to any column
    if self.into and #self.open > self.into.depth then self.unsure[#self.unsure + 1] = #self.found end
  end
end

-- The names in the bracket at i, by their place in it, and what comes after it
function Reader:names(i)
  local names, item = {}, 1
  i = i + 1
  while self.kinds[i] and not self:is(i, ")") do
    if self:is(i, ",") then item = item + 1 end
    if self.kinds[i] == "word" or self.kinds[i] == "quoted" then names[item] = self.texts[i] end
    i = i + 1
  end
  return names, i + 1
end

-- Rows of values from token i on. Returns the last token, and which value of its row each ? is: { { n, item }, ... }
function Reader:rows(i, columns)
  local items, depth = {}, #self.open
  while true do
    if self:is(i, "ROW") then i = i + 1 end
    if not self:is(i, "(") then return i - 1, items end
    self:push(nil, "(", columns)
    i = i + 1
    while self.kinds[i] and not (self:is(i, ")") and #self.open == depth + 1) do
      local before = #self.found
      i = self:token(i)
      for n = before + 1, #self.found do items[#items + 1] = { n, self.open[depth + 1].item } end
      i = i + 1
    end
    self:pop()
    self:end_of_expression()
    if not self:is(i + 1, ",") then return i, items end
    i = i + 2
  end
end

-- INSERT [OR ...|IGNORE] INTO table [AS alias] [(columns)], then VALUES (...), (...), or SELECT ..., or SET column = ...
function Reader:insert(at)
  local i, columns = at + 1, {}
  if self:is(i, "(") then
    -- MERGE's INSERT (columns) VALUES (...), or the function REPLACE(...)
    columns, i = self:names(i)
    return self:is(i, "VALUES") and (self:rows(i + 1, columns)) or at
  end
  while self.kinds[i] == "word" and BEFORE_TABLE[self.texts[i]:upper()] do i = i + 1 end
  i = i + 1
  while self:is(i, ".") do i = i + 2 end -- schema.table
  if self:is(i, "AS") then i = i + 2 end
  if self:is(i, "(") and not self:is(i + 1, "SELECT") and not self:is(i + 1, "WITH") then columns, i = self:names(i) end
  self:end_of_expression()
  while self.kinds[i] and not (self:is(i, "VALUES") or self:is(i + 1, "(") or self:is(i, "SELECT") or self:is(i, "SET")
    or self:is(i, "WITH") or self:is(i, "(")) do i = i + 1 end -- (what other databases have between them)
  if self:is(i, "VALUES") or self:is(i, "VALUE") then return (self:rows(i + 1, columns)) end
  self.into = { depth = #self.open + (self:is(i, "(") and 1 or 0), columns = columns }
  return i - 1
end

-- The values of INSERT INTO table (columns) SELECT ..., ...
function Reader:selected(i)
  local depth = #self.open
  self:push(nil, "(", self.into.columns)
  i = i + 1
  while self.kinds[i] do
    if #self.open == depth + 1 and (self:is(i, "FROM") or self:is(i, "WHERE") or self:is(i, "UNION") or self:is(i, "ON")
      or self:is(i, ")")) then break end
    i = self:token(i) + 1
  end
  while #self.open > depth do table.remove(self.open) end
  self:end_of_expression()
  return i - 1
end

-- VALUES that aren't an INSERT's: (VALUES (?, ?)) AS source (id, token), and MySQL's VALUES(column)
function Reader:values(i)
  if self:is(i + 3, ")") and self.kinds[i + 2] ~= "mark" then return i end
  local last, items = self:rows(i + 1, {})
  local at = last + 1
  if self:is(at, ")") then
    at = at + (self:is(at + 1, "AS") and 3 or 2)
    if self:is(at, "(") then
      local columns = self:names(at)
      for _, item in ipairs(items) do
        local known = {}
        for _, name in ipairs(self.found[item[1]]) do
          if name ~= M.UNKNOWN then known[#known + 1] = name end
        end
        known[#known + 1] = columns[item[2]] or M.UNKNOWN
        self.found[item[1]] = known
      end
    end
  end
  return last
end

function Reader:word(i, quoted)
  local top = self:top()
  local word = not quoted and self.texts[i]:upper() or nil
  local does = word and WORDS[word]
  if word == "INSERT" or word == "REPLACE" then return self:insert(i) end
  if word == "VALUES" and (self:is(i + 1, "(") or self:is(i + 1, "ROW")) then return self:values(i) end
  if word == "SELECT" and self.into and self.into.depth == #self.open then return self:selected(i) end
  if word == "CASE" then
    self:push(top.column or top.outer, "CASE")
  elseif word == "END" and top.is == "CASE" then
    self:pop()
  elseif does == "compare" then
    top.column, top.row = top.last or top.column, top.tuple
    top.between = word == "BETWEEN"
  elseif word == "AND" and top.between then
    top.between = false -- BETWEEN ? AND ?
  elseif does == "end" then
    self:end_of_expression()
    top.query = top.query or word == "SELECT"
  elseif does == nil and not self:is(i + 1, "(") then -- (a name before a bracket is a function's)
    top.last, top.tuple = self.texts[i], nil
    self:name(top, top.last)
    self:belongs(top, { top.last })
  end
  return i
end

-- Reads token i and returns the last one that was read with it
function Reader:token(i)
  local kind, text, top = self.kinds[i], self.texts[i], self:top()
  if kind == "mark" then
    self:placeholder()
  elseif kind == "compare" then
    top.column, top.row = top.last or top.column, top.tuple
  elseif kind == "quoted" or kind == "word" then
    return self:word(i, kind == "quoted")
  elseif text == "(" or text == "[" then
    self:bracket(i)
  elseif text == ")" or (text == "]" and top.is == "[") then
    self:pop()
  elseif text == "," then
    self:end_of_expression(true)
  elseif text == ";" then
    self:end_of_expression()
    self.into = nil
  end
  return i
end

local function read(sql, escapes)
  local reader = setmetatable({ kinds = {}, texts = {}, found = {}, open = {}, unsure = {}, steps = 0 }, Reader)
  local at, n = 1, 0
  while at <= #sql do
    local kind, stop, text = token_at(sql, at, escapes)
    if kind ~= "skip" then
      n = n + 1
      reader.kinds[n] = kind
      reader.texts[n] = kind == "text" and "'" or text or sql:sub(at, stop)
    end
    at = stop + 1
  end
  reader:push()
  local i = 1
  while i <= n do i = reader:token(i) + 1 end
  for _, mark in ipairs(reader.unsure) do
    if #reader.found[mark] == 0 then reader.found[mark][1] = M.UNKNOWN end
  end
  return reader.found
end

-- The columns of each ? of a statement that got `count` values, in order: { { "name", ... }, ... }. A statement that has
-- another number of them was misread, or is wrong, and then nothing is said about any of them.
function M.columns(sql, count)
  -- Whether \' ends a text depends on the server (in SQLite it does)
  for _, escapes in ipairs(#sql <= LONGEST and { false, true } or {}) do
    local ok, found = pcall(read, sql, escapes)
    if ok and #found == count then return found end
  end
  local unknown = {}
  for i = 1, count do unknown[i] = { M.UNKNOWN } end
  return unknown
end

return M
