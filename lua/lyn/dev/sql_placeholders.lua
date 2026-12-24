-- Tells which columns the ? of a statement belong to: those a value is stored in or compared with. The profiler hides
-- the values of sensitive ones. It reads the statement's words, not its grammar: a value belongs to every column of its
-- expression, on both sides of the = (COALESCE(token, '') = ?). Where it can't tell, it says so (UNKNOWN), and the value
-- is treated as one that could be a secret.
local Mask = require("lyn.dev.mask")

local M = {}

-- Stands for a column whose name the statement doesn't tell, as in INSERT INTO users VALUES (?, ?)
M.UNKNOWN = "?"

local LONGEST = 200000 -- longer statements aren't read: a request must not wait for its profile
local DEEPEST = 500    -- nor are those with more brackets in one another
local LONGEST_NAME = 200 -- a longer text isn't looked at for the name of a secret
local MOST = 50        -- an expression with more columns than this has UNKNOWN for the rest

-- Words that aren't columns. Those that begin another expression: "any" anywhere; "query" only as a part of a query, not
-- in EXTRACT(YEAR FROM token); "tables" as that, and what follows is where the rows come from.
local WORDS = {}
for does, words in pairs({
  any = "AND OR WHERE ON HAVING SELECT LIMIT OFFSET FETCH ORDER GROUP PARTITION RETURNING UNION INTERSECT EXCEPT MINUS UPDATE"
    .. " DELETE VALUES WHEN THEN ELSE",
  query = "SET WINDOW",
  tables = "FROM JOIN USING WITH",
  nothing = "LIKE ILIKE IN BETWEEN IS REGEXP RLIKE GLOB MATCH SIMILAR NOT NULL ALL ANY SOME DISTINCT AS TO BINARY TRUE FALSE"
    .. " DEFAULT ESCAPE COLLATE BY FOR ASC DESC ARRAY ROW RECURSIVE END",
}) do
  for word in words:gmatch("%a+") do WORDS[word] = does end
end

local function set(words)
  local out = {}
  for word in words:gmatch("%S+") do out[word] = true end
  return out
end

local BEFORE_TABLE = set("OR REPLACE IGNORE ROLLBACK ABORT FAIL LOW_PRIORITY HIGH_PRIORITY DELAYED INTO") -- after INSERT
local QUERIES = set("SELECT WITH UPDATE DELETE VALUES")
local COMBINES = set("UNION INTERSECT EXCEPT MINUS")
local COMPARES = set("= < > ! IN NOT ROW") -- what is between (a, b) and (?, ?)

-- Names in the order they came. from: which bracket of the expression each is from (0: none, it is its own; -1: several)
local function new_names() return { list = {}, from = {} } end

local function add(names, name, bracket)
  if names.from[name] == nil and #names.list >= MOST then name = M.UNKNOWN end
  local was = names.from[name]
  if was == nil then names.list[#names.list + 1] = name end
  names.from[name] = (was == nil or was == bracket) and bracket or -1
end

-- The same names after this one
local function with_first(name, names)
  local out = { list = { name }, from = { [name] = 0 } }
  for _, other in ipairs(names.list) do
    if other ~= name then
      out.list[#out.list + 1] = other
      out.from[other] = names.from[other]
    end
  end
  return out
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

-- What is at `at`: its kind, where it ends (nil: it doesn't, so it began somewhere else than it looks, or it can't be
-- told which value it gets), and its text when that isn't what is written there. ahead: where the next sign is that ends a
-- name in [ ], or that can't be in one; kept, so that thousands of [ don't each look for it
local function token_at(sql, at, escapes, ahead)
  local c = sql:sub(at, at)
  local stop = select(2, sql:find("^%s+", at))
  if stop then return "skip", stop end
  local two = sql:sub(at, at + 1)
  if two == "--" then return "skip", (sql:find("\n", at, true) or #sql + 1) - 1 end
  if two == "/*" then return "skip", select(2, sql:find("*/", at + 2, true)) or #sql end
  if two == "::" or two == "??" then return "rest", at + 1 end -- (operators of PostgreSQL)
  if c == "'" then return "text", quoted_end(sql, at, "'", escapes) end
  if c == '"' or c == "`" then
    stop = quoted_end(sql, at, c)
    return "quoted", stop, stop and (sql:sub(at + 1, stop - 1):gsub(c .. c, c))
  end
  if c == "[" then
    if ahead.at <= at then ahead.at = sql:find("[%]?:',]", at + 1) or #sql + 1 end
    if ahead.at > at + 1 and sql:sub(ahead.at, ahead.at) == "]" then return "quoted", ahead.at, sql:sub(at + 1, ahead.at - 1) end
  elseif c == "$" then
    local tag = sql:match("^%$[%a_][%w_]*%$", at) or two == "$$" and two
    if tag then return "text", (select(2, sql:find(tag, at + #tag, true))) end
  elseif c == "?" then
    return "mark", not sql:find("^%d", at + 1) and at or nil -- (?2 says itself which value it gets)
  elseif c == ":" then
    stop = select(2, sql:find("^:[%a_][%w_]*", at)) -- a placeholder with a name: nothing here has values for one
    if stop then return "text", stop end
  end
  stop = select(2, sql:find("^[%a_\128-\255][%w_$#\128-\255]*", at))
  if stop then return "word", stop end
  return "rest", select(2, sql:find("^%d[%w_.]*", at)) or at
end

-- Whether token i is this word or sign (not in quotes)
function Reader:is(i, text) return self.upper[i] == text end

-- ---------------------------------------------------------------------------------------------------------------
-- What each ? belongs to
-- ---------------------------------------------------------------------------------------------------------------

function Reader:top() return self.open[#self.open] end

-- The place of an expression that isn't read to its end yet
function Reader:reserve(bracket)
  if not bracket.at then
    self.expressions[#self.expressions + 1] = false
    bracket.at = #self.expressions
  end
  return bracket.at
end

-- An open bracket; the statement itself is the first. is: what opened it, "(", "[", "CASE" or "VALUES". within: the
-- expression it is a part of. source: when it is one of a query's tables, the word before them. query: whether it is one,
-- whose commas end an expression. given: the columns whose values it stands for. into: the columns that the SELECT in it
-- is stored in. list, item: the columns of a row's values (or their place in `later`), and which comes now. operand:
-- whether it is CASE a WHEN ...; kept: the expression that its WHENs are compared with. parts, part: the only name in
-- each of its parts (false: there is another), and which comes now.
-- Of the expression that is read now: names; marks: its ?; at: its number, if it has one; between: whether the next AND is
-- BETWEEN's; gives: whether its columns are among `given`; tables: as source; fresh: when a SELECT can follow.
-- Of `(a, b) =`, whose values come next: tuple, its names by place; tuple_end, its last token.
function Reader:push(is, list)
  if #self.open > DEEPEST then error("too many open brackets", 0) end
  local top, within, source, into = self:top(), nil, nil, nil
  if top then
    within = self:reserve(top)
    source = top.tables or not (top.query and list == nil) and top.source or nil
    into = is == "(" and top.fresh and top.into or nil
  end
  self.brackets = self.brackets + 1
  self.open[#self.open + 1] = {
    is = is, number = self.brackets, within = within, source = source, query = is == "" or list ~= nil, given = new_names(),
    into = into, list = list, item = 0, parts = {}, part = 1,
    names = new_names(), marks = {}, gives = is == "(" or is == "[", fresh = is == "(",
  }
  return self:top()
end

function Reader:name(name, bracket)
  local top = self:top()
  add(top.names, name, bracket)
  top.parts[top.part] = top.parts[top.part] == nil and name
end

local function restore(bracket)
  bracket.names, bracket.marks, bracket.at = bracket.kept.names, bracket.kept.marks, bracket.kept.at
  bracket.kept = nil
end

function Reader:pop(i)
  if #self.open == 1 then return end -- (nothing is open: the statement is wrong)
  self:end_of_expression()
  local closed = self:top()
  if closed.kept then
    restore(closed)
    closed.gives = false
    self:end_of_expression()
  end
  self.open[#self.open] = nil
  for _, name in ipairs(closed.given.list) do self:name(name, closed.number) end -- LOWER(token) = ?
  local top = self:top()
  top.fresh = false
  top.tuple, top.tuple_end = nil, i
  if closed.is == "(" and closed.part > 1 and not closed.called then
    top.tuple = closed.parts
    for part = 1, closed.part do
      if not closed.parts[part] then top.tuple = nil break end
    end
  end
end

-- The bracket at token i opens: (, or [ of an array
function Reader:bracket(i)
  local top, before = self:top(), i - 1
  while COMPARES[self.upper[before]] do before = before - 1 end
  local row = top.row or before < i - 1 and before == top.tuple_end and top.tuple or nil
  local rows = self:is(i + 1, "(")
  if row and not rows and not QUERIES[self.upper[i + 1]] then
    -- (id, token) = (?, ?): by their place
    local list = {}
    for part, name in ipairs(row) do list[part - 1] = name end
    self:push("VALUES", list).within = nil
    return
  end
  local opened = self:push(self.texts[i])
  opened.row = rows and row or nil -- (id, token) IN ((?, ?), (?, ?))
  opened.called = self.kinds[i - 1] == "quoted" or self.kinds[i - 1] == "word" and not WORDS[self.upper[i - 1]]
end

function Reader:end_of_expression()
  local top = self:top()
  if top.gives then
    for _, name in ipairs(top.names.list) do add(top.given, name, 0) end
  end
  if #top.marks > 0 or top.at then
    local names = top.names
    if top.tables and top.at then names = with_first(M.UNKNOWN, names) end -- FROM unnest(?, ?) AS new (id, t)
    -- A value of a query that is one of the tables of another: where that puts it isn't followed. MERGE's USING calls its
    -- values what the table does
    local value = top.source ~= nil and top.query and (top.list ~= nil or top.gives)
    if value and (top.source ~= "USING" or #names.list == 0 and top.list == nil) then names = with_first(M.UNKNOWN, names) end
    if type(top.list) == "number" then
      names = with_first("\0" .. top.list .. " " .. top.item, names)
    elseif top.list then
      names = with_first(top.list[top.item] or M.UNKNOWN, names)
    end
    local expression = {
      names = names,
      within = not (top.source ~= nil and top.query and not value) and top.within or nil,
      bracket = (#top.given.list == 0 and top.is ~= "CASE") and 0 or top.number,
      sees = value and "brackets" or "all", -- what it takes over from around it: all, or columns from other brackets only
    }
    if top.at then
      self.expressions[top.at] = expression
    else
      -- (one for all that are alike: a statement may have 65,535 values)
      local key = (expression.within or "") .. " " .. expression.bracket .. " " .. expression.sees .. "\0" .. table.concat(names.list, "\0")
      if not self.alike[key] then
        self.expressions[#self.expressions + 1] = expression
        self.alike[key] = #self.expressions
      end
      top.at = self.alike[key]
    end
    for _, mark in ipairs(top.marks) do self.places[mark] = top.at end
  end
  top.names, top.marks, top.at, top.between, top.fresh = new_names(), {}, nil, false, false
end

-- What begins with one of a query's words
function Reader:clause(word)
  self:end_of_expression()
  local top = self:top()
  self.broken = self.broken or top.is == "CASE"
  top.query = top.query or QUERIES[word] == true
  top.gives = word == "SELECT" or word == "VALUES" or not top.query
  top.list = word == "SELECT" and top.into or nil
  top.item = 0
  top.tables = WORDS[word] == "tables" and word or nil
  top.fresh = COMBINES[word] == true
end

-- CASE [a] WHEN ... THEN ... ELSE ...: its value is one after THEN or ELSE, the others are only looked at
function Reader:when(word)
  local top = self:top()
  if not top.operand then
    self:end_of_expression()
  elseif word == "WHEN" then
    if top.kept then
      self:end_of_expression()
      restore(top)
    end
  elseif not top.gives then
    top.kept = { names = top.names, marks = top.marks, at = top.at }
    top.names, top.marks, top.at = new_names(), {}, nil
  else
    self:end_of_expression()
  end
  top.gives = word ~= "WHEN"
end

-- The names in the bracket at i, by their place in it (from 0), and what comes after it; nil when it isn't a list of names
function Reader:names_at(i)
  if not self:is(i, "(") then return nil end
  local names, item = {}, 0
  i = i + 1
  while self.kinds[i] and not self:is(i, ")") do
    if (self.kinds[i] == "word" or self.kinds[i] == "quoted") and not names[item] then
      names[item] = self.texts[i]
    elseif self:is(i, ",") then
      item = item + 1
    else
      return nil
    end
    i = i + 1
  end
  return names, i + 1
end

-- Rows of values from token i on. columns: theirs, or the place in `later` where these will be. Returns the last token.
function Reader:rows(i, columns)
  self:clause("VALUES")
  local depth = #self.open
  while true do
    if self:is(i, "ROW") then i = i + 1 end
    if not self:is(i, "(") then return i - 1 end
    self:push("VALUES", columns)
    i = i + 1
    while self.kinds[i] and not (self:is(i, ")") and #self.open == depth + 1) do i = self:token(i) + 1 end
    self.broken = self.broken or not self.kinds[i]
    self:pop(i)
    if not self:is(i + 1, ",") then return i end
    i = i + 2
  end
end

-- INSERT [OR ...|IGNORE] INTO table [AS alias] [(columns)], then VALUES (...), (...), or SELECT ..., or SET column = ...
function Reader:insert(at)
  local i = at + 1
  if self:is(i, "(") then
    -- MERGE's INSERT (columns) VALUES (...), or the function INSERT(...) or REPLACE(...)
    local columns, after = self:names_at(i)
    return columns and self:is(after, "VALUES") and self:rows(after + 1, columns) or at
  end
  while self.kinds[i] == "word" and BEFORE_TABLE[self.upper[i]] do i = i + 1 end
  i = i + 1
  while self:is(i, ".") do i = i + 2 end -- schema.table
  if self:is(i, "AS") then i = i + 2 end
  local columns, after = self:names_at(i)
  if columns then i = after end
  columns = columns or {}
  local top = self:top()
  top.query = true
  top.source, top.within = nil, nil -- (WITH x AS (INSERT ...): the values are stored, whatever x is used for)
  while self.kinds[i] and not (self:is(i, "VALUES") or self:is(i + 1, "(") or self:is(i, "SELECT") or self:is(i, "SET")
    or self:is(i, "WITH") or self:is(i, "(")) do i = i + 1 end -- (what other databases have between them)
  if self:is(i, "VALUES") or self:is(i, "VALUE") then return self:rows(i + 1, columns) end
  self:clause("")
  top.fresh, top.into = true, columns
  return i - 1
end

-- VALUES that aren't an INSERT's: (VALUES (?, ?)) AS source (id, token), and MySQL's VALUES(column)
function Reader:values(i)
  if self:is(i + 3, ")") and self.kinds[i + 2] ~= "mark" then return i end
  local top = self:top()
  if top.into then return self:rows(i + 1, top.into) end
  local number = #self.later + 1
  self.later[number] = {}
  local last = self:rows(i + 1, number)
  local at = last + 1
  if self:is(at, ")") then
    at = at + (self:is(at + 1, "AS") and 3 or 2)
    local names, after = self:names_at(at)
    if names then
      self.later[number] = names
      self:pop(last + 1)
      return after - 1
    end
  end
  return last
end

function Reader:word(i, quoted)
  local top = self:top()
  local word = not quoted and self.upper[i] or nil
  local does = word and WORDS[word]
  if word == "INSERT" or word == "REPLACE" then return self:insert(i) end
  if word == "VALUES" and (self:is(i + 1, "(") or self:is(i + 1, "ROW")) then return self:values(i) end
  if word == "CASE" then
    self:push("CASE").operand = not self:is(i + 1, "WHEN")
  elseif word == "END" and top.is == "CASE" then
    self:pop(i)
  elseif not does then
    -- (a name before a bracket is a function's, one before a dot a table's, one after :: a type's)
    if self:is(i + 1, "(") then
      if Mask.is_secret_name(self.texts[i]) then self:name(self.texts[i], 0) end -- set_password(?, ?)
    elseif not (self:is(i + 1, ".") or self:is(i - 1, "::")) then
      if word == "TABLE" and self:is(i - 1, "(") then self:name(M.UNKNOWN, 0) end -- (TABLE t) = ?
      if top.query and not top.tables and self:is(i - 1, "AS") then self:alias(self.texts[i], top.names) end
      self:name(self.texts[i], 0)
      top.fresh = false
    end
  elseif does == "nothing" then
    top.between = top.between or word == "BETWEEN"
  elseif word == "AND" and top.between then
    top.between = false -- BETWEEN ? AND ?
  elseif top.is == "CASE" and (word == "WHEN" or word == "THEN" or word == "ELSE") then
    self:when(word)
  elseif word == "AND" or word == "OR" then
    self:end_of_expression()
  elseif word == "WITH" then -- (not that of TIMESTAMP WITH TIME ZONE)
    if top.fresh or top.query and #top.names.list == 0 and #top.marks == 0 then self:clause(word) end
  elseif (does == "any" or top.query) and not ((word == "FROM" or word == "ON") and self:is(i - 1, "DISTINCT")) then
    self:clause(word)
  end
  return i
end

-- What another name stands for: SELECT token AS t
function Reader:alias(name, names)
  if #names.list == 0 then return end
  name = name:upper()
  local all = self.aliases[name] or new_names()
  self.aliases[name] = all
  for _, column in ipairs(names.list) do add(all, column, 0) end
end

local BEFORE_STAR = set(". , SELECT DISTINCT ALL")

-- Reads token i and returns the last one that was read with it
function Reader:token(i)
  local kind, sign, top = self.kinds[i], self.upper[i], self:top()
  if kind == "mark" then
    self.count = self.count + 1
    top.marks[#top.marks + 1] = self.count
  elseif kind == "quoted" or kind == "word" then
    return self:word(i, kind == "quoted")
  elseif kind == "text" then
    -- The key of a secret in JSON: data->>'token' = ?, json_set(data, '$.token', ?)
    if self.texts[i] ~= "'" then self:name(self.texts[i], 0) end
  elseif sign == "(" or sign == "[" then
    self:bracket(i)
  elseif sign == ")" or (sign == "]" and top.is == "[") then
    self.broken = self.broken or #self.open == 1
    self:pop(i)
  elseif sign == "," then
    top.part = top.part + 1
    if top.query then
      self:end_of_expression()
      top.item = top.item + 1
    end
  elseif sign == ";" then
    self.broken = self.broken or #self.open > 1
    self:clause("")
    top.into = nil
  elseif sign == "*" and BEFORE_STAR[self.upper[i - 1]] then
    if top.list then top.list = {} end -- SELECT u.*, ?: how many columns come before it isn't known
    self:name(M.UNKNOWN, 0) -- (SELECT * FROM u) = ?
  end
  return i
end

-- The columns that an expression has from those around it: without what they have from its own bracket. In
-- (a = ? OR token = ?) the first value isn't the token.
local function around(outer, names, bracket, sees)
  local out = new_names()
  for _, name in ipairs(outer.list) do add(out, name, 0) end
  for _, name in ipairs(names.list) do
    local from = names.from[name]
    if (bracket == 0 or from ~= bracket) and (sees == "all" or from ~= 0) then add(out, name, 0) end
  end
  return out
end

-- The columns of each ?, in order
function Reader:result()
  local surroundings, columns, alike, out = {}, {}, {}, {}
  for at, e in ipairs(self.expressions) do
    local outer = new_names()
    if e.within then -- (what a bracket is in has a lower number, so it is known by now)
      local names, bracket = self.expressions[e.within].names, 0
      for _, from in pairs(names.from) do if from == e.bracket then bracket = from end end
      local key = e.within .. " " .. bracket .. " " .. e.sees
      alike[key] = alike[key] or around(surroundings[e.within], names, bracket, e.sees)
      outer = alike[key]
    end
    surroundings[at] = outer
    local told, seen, i = {}, {}, 1
    for _, names in ipairs({ outer, e.names }) do
      for _, name in ipairs(names.list) do
        local list, item = name:match("^%z(%d+) (%d+)$") -- its name came after the rows
        if list then name = self.later[tonumber(list)][tonumber(item)] or M.UNKNOWN end
        if not seen[name] then
          seen[name] = true
          told[#told + 1] = name
        end
      end
    end
    -- and the columns that these names stand for
    while told[i] and next(self.aliases) do
      local all = self.aliases[told[i]:upper()]
      for _, name in ipairs(all and all.list or {}) do
        if #told >= MOST then name = M.UNKNOWN end
        if not seen[name] then
          seen[name] = true
          told[#told + 1] = name
        end
        if seen[M.UNKNOWN] and #told >= MOST then i = #told break end -- (full: any more would say the same)
      end
      i = i + 1
    end
    columns[at] = told
  end
  for mark = 1, self.count do out[mark] = columns[self.places[mark]] end
  return out
end

local function read(sql, escapes)
  local reader = setmetatable({ kinds = {}, texts = {}, upper = {}, open = {}, brackets = 0, expressions = {}, alike = {},
    places = {}, later = {}, aliases = {}, count = 0 }, Reader)
  local at, n, ahead = 1, 0, { at = 0 }
  while at <= #sql do
    local kind, stop, text = token_at(sql, at, escapes, ahead)
    if not stop then return nil end
    if kind ~= "skip" then
      n = n + 1
      reader.kinds[n] = kind
      if kind == "text" then
        text = stop - at < LONGEST_NAME and sql:sub(at, stop) or ""
        text = text:sub(1, 1) ~= ":" and Mask.is_secret_name(text) and text or "'"
      end
      reader.texts[n] = text or sql:sub(at, stop)
      reader.upper[n] = kind ~= "text" and kind ~= "quoted" and reader.texts[n]:upper()
    end
    at = stop + 1
  end
  reader:push("")
  local i = 1
  while i <= n do i = reader:token(i) + 1 end
  if reader.broken or #reader.open > 1 then return nil end
  reader:end_of_expression()
  return reader:result()
end

-- The columns of each ? of a statement that got `count` values, in order: { { "name", ... }, ... }. A statement that has
-- another number of them was misread, or is wrong, and then nothing is said about any of them.
function M.columns(sql, count)
  -- Whether \' ends a text depends on the server (in SQLite it does): where both can be, a value has the columns of either
  local readings = {}
  for _, escapes in ipairs(#sql > LONGEST and {} or sql:find("\\'", 1, true) and { false, true } or { false }) do
    local ok, found = pcall(read, sql, escapes)
    if ok and found and #found == count then readings[#readings + 1] = found end
  end
  if readings[2] then
    for i, columns in ipairs(readings[2]) do
      local names = new_names()
      for _, reading in ipairs({ readings[1][i], columns }) do
        for _, name in ipairs(reading) do add(names, name, 0) end
      end
      readings[1][i] = names.list
    end
  end
  if readings[1] then return readings[1] end
  local unknown = {}
  for i = 1, count do unknown[i] = { M.UNKNOWN } end
  return unknown
end

return M
