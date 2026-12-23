-- An error names the .lynl file and the line of the statement or the {...} it is in, wherever that is.
local T = require("harness")
local S = require("support")
local AppTester = require("lyn.testing.app_tester")
local Lyn = require("lyn")
local fs = require("lyn.util.fs")
local json = require("lyn.util.json")

-- Each "@n" is a place that fails when ?at=n (n: its number), and is replaced by code
local PAGE = [==[
-- A page with places that can fail
local function helper(x)
  @
  return x
end

local function badge(x)
  return <b
    title={@}
  >
    {x}
    {@}
  </b>
end

function Card(props, children)
  @
  return (
    <div class="card">
      <h2>{@}</h2>
      {children}
      {table_map({ 1, 2 }, function(i)
        @
        return (
          <p>
            {i}
            {@}
          </p>
        )
      end)}
      {@}
    </div>
  )
end

-- With state, a list, conditions and handlers over several lines
function Index()
  local open = state(true)
  local rows = state({ 1, 2 })
  @
  local function toggle()
    open = not open
    rows = {}
  end
  if not open then
    return <p>closed</p>
  end
  return (
    <main>
      <Card
        first={1}
        second={@}
      >
        <i>{@}</i>
      </Card>
      <button
        onClick={function()
          toggle()
          rows = { 3 }
        end}
      >{@}</button>
      {open and (
        <section
          class={@}
        >
          {table_map(rows, function(r)
            return (
              <li key={r}>
                <b>{r}</b>
                {@}
              </li>
            )
          end)}
          <em>{@}</em>
        </section>
      )}
      <textarea
        value={@}
      ></textarea>
      {badge(1)}
      {helper(2)}
      <After />
    </main>
  )
end

function After()
  local x = 1
  @
  return <p>
    {x}
    {-- a comment
      @}
  </p>
end
]==]

-- The page with its places filled in, and the line of each
local function filled(newline)
  local lines, out, n = {}, {}, 0
  for line in PAGE:gmatch("([^\n]*)\n") do
    out[#out + 1] = line:gsub("@", function()
      n = n + 1
      lines[n] = #out + 1
      return "fail_at(" .. n .. ")"
    end)
  end
  return table.concat(out, newline) .. newline, lines
end

local function failing(fn)
  rawset(_G, "fail_at", function(n)
    if n == rawget(_G, "fail_now") then error("place " .. n, 2) end
    return ""
  end)
  local ok, err = pcall(fn)
  rawset(_G, "fail_at", nil)
  rawset(_G, "fail_now", nil)
  if not ok then error(err, 0) end
end

T.test("an error on a page names its line of the .lynl file, in statements and in markup of several lines", function()
  for how, newline in pairs({ unix = "\n", windows = "\r\n", linked = "\n" }) do
    local source, lines = filled(newline)
    T.ok(#lines >= 17, #lines .. " places")
    S.with_project({ ["ui/pages/index.lynl"] = source }, function(dir, project)
      if how == "linked" then -- (a storage folder that releases share, macOS's /var)
        local shared = fs.mkdtemp("lyn-shared")
        os.execute("ln -s '" .. shared .. "' '" .. dir .. "/.lyn-cache'")
      end
      local app = Lyn.App.new(project)
      app:hot()
      local t = AppTester.new(app)
      failing(function()
        T.same({ t:get("/", { Accept = "application/json" }).status, t:get("/", { Accept = "application/json" }).body:match("^{.*") }, { 200 })
        for n, line in ipairs(lines) do
          rawset(_G, "fail_now", n)
          local answer = t:get("/", { Accept = "application/json" })
          T.same(answer.status, 500, "place " .. n .. " on line " .. line)
          local d = json.decode(answer.body)
          T.same({ d.line, d.file, d.error }, { line, dir .. "/ui/pages/index.lynl", "ui/pages/index.lynl:" .. line .. ": place " .. n }, how)
          T.contains(t:get("/").body, '<div class="line active"><span class="ln">' .. line .. "</span>")
        end
      end)
    end)
  end
end)

T.test("a mistake in one file: `lynlua compile` and `check` name it", function()
  local Application = require("lyn.cli.application")
  S.with_project({ ["ui/pages/index.lynl"] = "function Index()\n  return <p>\n    <button on:click={1}>x</button>\n  </p>\nend\n" }, function(dir)
    for _, args in ipairs({ { "compile", "ui/pages/index.lynl" }, { "check" } }) do
      local said = {}
      local app = Application.new({ cwd = dir, out = function() end, err = function(line) said[#said + 1] = line end })
      T.same(app:run(args), 1)
      T.contains(table.concat(said, "\n"), "ui/pages/index.lynl:3:")
    end
  end)
end)

T.test("live() of a query that is no call of one function compiles", function()
  local out = require("lyn.compiler.file_compiler").compile('function Index()\n  local rows = live(db("notes"):where("a", 1):get())\n  return <p>{#rows}</p>\nend\n', { path = "x.lynl" })
  T.ok(load(out.lua_code))
  T.contains(require("lyn.compiler.file_compiler").compile('function f(a) return a end\nfunction Index()\n  local rows = live(f("a)"))\n  return <p>{#rows}</p>\nend\n', { path = "x.lynl" }).lua_code, '"f", {"a)"}')
end)
