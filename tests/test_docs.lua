-- The guides: their code compiles, their JSON is JSON, and their links lead somewhere.
local T = require("harness")
local S = require("support")
local Cli = require("lyn.cli.application")
local fs = require("lyn.util.fs")
local json = require("lyn.util.json")

local ROOT = fs.realpath(".")

local function guides()
  local out = { "README.md", "llms.txt" }
  for _, entry in ipairs(fs.readdir(fs.join(ROOT, "docs"))) do
    local name = entry.name
    if name:match("%.md$") then out[#out + 1] = "docs/" .. name end
  end
  return out
end

-- Every ``` block of a guide: { file, line, kind, code }
local function blocks(file)
  local out, open, number = {}, nil, 0
  for line in (fs.read_file(fs.join(ROOT, file)) .. "\n"):gmatch("(.-)\n") do
    number = number + 1
    local indent, kind = line:match("^(%s*)```(%w*)")
    if kind and open then
      open.code = table.concat(open, "\n")
      out[#out + 1], open = open, nil
    elseif kind then
      open = { where = file .. ":" .. number, kind = kind, indent = #indent }
    elseif open then
      open[#open + 1] = line:sub(open.indent + 1)
    end
  end
  return out, open
end

local function works(code)
  local fn, err = loadstring(code)
  if fn then return true end
  if pcall(S.compiles, "lynl", code, "sample") or pcall(S.compiles, "markup", code, "sample") then return true end
  return false, err
end

T.test("guides: Lua and JSON samples are what they say", function()
  local problems, samples = {}, 0
  for _, file in ipairs(guides()) do
    local found, open = blocks(file)
    T.eq(open, nil, file .. ": a code block isn't closed")
    for _, block in ipairs(found) do
      local ok, err = true, nil
      if block.kind == "lua" then
        ok, err = works(block.code)
      elseif block.kind == "json" then
        ok, err = pcall(json.decode, block.code)
      end
      samples = samples + 1
      if not ok then problems[#problems + 1] = block.where .. ": " .. tostring(err) end
    end
  end
  T.ok(samples > 200, samples .. " samples")
  T.eq(table.concat(problems, "\n"), "")
end)

T.test("guides: links lead to files and headings that are there", function()
  -- As GitHub makes a heading's address
  local function anchors(file)
    local out = {}
    for heading in ("\n" .. fs.read_file(file)):gmatch("\n#+ +([^\n]+)") do
      local slug = heading:gsub("%[([^%]]*)%]%([^)]*%)", "%1"):lower():gsub("[%z\1-\127]", function(c)
        return c:match("[%w _-]") and c or ""
      end):gsub("\226\128[\147\148]", ""):gsub(" ", "-")
      out[slug] = true
    end
    return out
  end
  local problems = {}
  for _, file in ipairs(guides()) do
    local text = fs.read_file(fs.join(ROOT, file)):gsub("```.-```", "")
    for target in text:gmatch("%]%(([^)%s]+)%)") do
      if not target:match("^%a+:") then
        local path, anchor = target:match("^([^#]*)#?(.*)$")
        local full = path == "" and fs.join(ROOT, file) or fs.join(ROOT, fs.dirname(file), path)
        if not fs.exists(full) then problems[#problems + 1] = file .. ": " .. target
        elseif anchor ~= "" and not anchors(full)[anchor] then problems[#problems + 1] = file .. ": no heading " .. target end
      end
    end
  end
  T.eq(table.concat(problems, "\n"), "")
end)

local function lynlua(dir, ...)
  local out = {}
  local cli = Cli.new({ cwd = dir, out = function(s) out[#out + 1] = tostring(s) end, err = error })
  T.eq(cli:run({ ... }), 0)
  return table.concat(out, "\n") .. "\n"
end

T.test("guides: a new app and the tutorial's pages are as Getting Started says", function()
  require("lyn").reset_all() -- (`list` shows every server function this process knows)
  local guide, dir = fs.read_file(fs.join(ROOT, "docs/getting-started.md")), fs.realpath(fs.mkdtemp("lyn-guide"))
  local made = lynlua(dir, "new", "my-app"):gsub(dir:gsub("%p", "%%%0"), "/path/to"):gsub("[^%s]*/bin/lynlua", "lynlua")
  T.contains(guide, made)
  local written = json.decode(fs.read_file(dir .. "/my-app/lyn.json"))
  for _, file in ipairs({ "docs/getting-started.md", "docs/project-structure.md" }) do
    for _, block in ipairs(blocks(file)) do
      if block.kind == "json" then T.same(json.decode(block.code), written, block.where) end
      local page = block.kind == "lua" and block.code:match("^%-%- (ui/pages/%w+%.lynl)\n")
      if page and not page:find("hello") then fs.write_file(dir .. "/my-app/" .. page, block.code) end
    end
  end
  T.contains(guide, lynlua(dir, "check", "my-app") .. lynlua(dir, "list", "my-app"))
  fs.rm_rf(dir)
end)
