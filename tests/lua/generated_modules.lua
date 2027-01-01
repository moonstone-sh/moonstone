-- Run in a real project created by tests/upstream/generated_modules.py.
local m = require("moonstone")
local t, p, v = m.target, m.project, m.variants
assert(t == require("moonstone.target") and p == require("moonstone.project"))
assert(v == require("moonstone.variants"))
local jit = rawget(_G, "jit")
local language = jit and "luajit" or "lua" .. _VERSION:gsub("%D", "")
assert(t.id == language .. "-" .. t.arch .. "-" .. t.os)
assert(t.family == (jit and "luajit" or "lua") and t.level == tonumber((_VERSION:gsub("%D", ""))))
assert(t.runtime.version ~= "" and t.runtime.abi ~= "")
assert(p.name == "fixture" and p.version == "0.1.0" and p.kind == "script")
local dep = assert(p.dependencies[1])
assert(dep.role == "runtime" and dep.version == t.runtime.version)
local variant = v.parse("fixture@" .. language .. ".lua")
if not variant then error("expected a tagged file") end
assert(variant.stem == "fixture" and variant.ext == ".lua" and variant.tags[1] == language)
assert(v.match(variant, t)[1] == 2)
local choice, index = v.select({variant}, true, t)
assert(choice == "variant" and index == 1)
assert(v.parse("foo.lua") == nil and v.parse("foo@linux@lua51.lua") == false)
assert(#v.suffixes(t) > 0)
local path = "src/?.lua"
assert(v.resolve("fixture", t, path) == "src/fixture@" .. language .. ".lua")
package.path = path .. ";" .. package.path
v.install()
v.install(t)
assert(require("fixture") == language)
print("PASS generated", t.id, t.runtime.version)
assert(not package.loaded["moonstone.transport"])
assert(m.env().ok and m.list().ok)
assert(m.project_at("."):sync({locked=true, offline=true}).ok)
local literal = "☾ ' \" $(exit 1) ; & % !"
assert(m.run("src/echo.lua", literal, "", "--").stdout == literal .. "| |--")
local ok, err = pcall(m.exec, "lua", "-e", "io.stderr:write('oops') os.exit(7)")
assert(not ok and err.code == 7 and err.stderr:find("oops"), tostring(err))
local lock = require("moonstone.lock")
assert(lock.profiles().ok and lock.packages().ok and lock.realizations().ok)
assert(lock.verify().ok and lock.export().ok and lock.graph().ok)
assert(require("moonstone.registry").list().ok and require("moonstone.store").list().ok)
local artifact = require("moonstone.artifact")
assert(artifact.create("test.tar.gz", {
  {path = "echo.lua", source = "src/echo.lua", mode = "0644"}
}).ok)
assert(artifact.hash("test.tar.gz").ok)
assert(m.init("child", {no_git = true, no_sync = true}).ok)
assert(m.add("path:child", {no_sync = true}).ok)
assert(m.remove("child", {no_sync = true}).ok)
print("PASS operations", t.id)

if not arg[1] then return end
package.path = arg[1] .. "/src/?.lua;" .. package.path
local q = require("quaver")
assert(q.version == "0.2.0" or q.version == "0.3.0", q.version)
local ctx = require("quaver.flavors").context({})
assert(ctx.target.id == t.id and ctx.runtime_known)
local load_source = rawget(_G, "loadstring") or load
for _, style in ipairs({"root", "direct"}) do
  local source = style == "root" and [[
local t = require("moonstone").target
local p = require("moonstone").project
]] or [[
local t = require("moonstone.target")
local p = require("moonstone.project")
]]
  source = source .. [[
if t.level < 51 then return require("unreachable") end
return function() return t.id .. "/" .. t.runtime.version .. "/" .. p.name .. "/" .. p.dependencies[1].role end
]]
  local function evaluate(code)
    local factory = assert(load_source(code))
    return factory()()
  end
  local expected = evaluate(source)
  assert(expected == table.concat({t.id, t.runtime.version, p.name, dep.role}, "/"))
  local optimized = q.optimizer.optimize(source, ctx)
  assert(not optimized:find("unreachable", 1, true))
  assert(evaluate(optimized) == expected)
  local built = q.build({entry="app", modules={app=source}, target_context=ctx,
                         mode="strict", minify={level="mangle"}})
  local bundle = q.bundle(built)
  assert(not bundle:find("unreachable", 1, true))
  assert(evaluate(bundle) == expected)
  print("PASS Quaver", style, expected, #bundle)
end

-- Cross builds must not fold a host runtime version into the target.
local foreign = {target={family="lua",level=54,arch="x86_64",os="linux"},runtime_known=false}
local dynamic = [[local t=require("moonstone.target")
return function() return t.runtime.version end]]
local result = q.optimizer.optimize(dynamic, foreign)
assert(result:find("t.runtime.version", 1, true))
local ok, err = pcall(q.build, {entry="app", mode="strict",
  modules={app='local name="moonstone"; return require(name)'}, target_context=ctx})
assert(not ok and err.code == "QV102", tostring(err))
