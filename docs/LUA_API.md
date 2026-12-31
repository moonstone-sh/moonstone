# Automate a project in Lua

Moonstone Next writes a typed Lua package when you run `moon sync`. No extra
dependency is needed. Save this as `scripts/check.lua` in a project with a
committed lock and run `moon run scripts/check.lua`.

```lua
local moon = require("moonstone")
print(moon.project.name, moon.target.id)
local result = moon.sync({ locked = true, offline = true })
print(result.code)
```

Offline replay needs an existing target profile and its cached inputs.
For a fresh machine use `moon sync --locked` first. To coordinate projects
with independent locks, see the [two-project example](../examples/multi-project/scripts/sync.lua).
Use `moon.project_at("apps/api"):sync({locked = true})` to select a directory.
The handle also accepts all the other operations below using colon syntax.
It does not register the project or change the caller's working directory.

| Operation | Purpose |
| --- | --- |
| `moon.init("child", {no_git = true, no_sync = true})` | Create a project. |
| `moon.add("path:child", {no_sync = true})` | Declare a dependency and defer sync. |
| `moon.remove("child")` | Remove a dependency. |
| `moon.sync({check = true})` | Check current state. Use `locked` for replay or `update` for a fresh resolution. |
| `moon.env()`, `moon.list()` | Inspect the environment and dependency list. |
| `moon.run("src/main.lua", "two words")` | Run a project-relative Lua file with one argument. |
| `moon.exec("lua", "-v")` | Execute a tool inside the project environment. |

Arguments are individual strings. Use snake_case option names. LuaLS
lists the supported fields. Unknown fields and conflicts raise argument
errors before a process starts.

## Read the outcome

```lua
local moon = require("moonstone")
local ok, result = pcall(moon.exec, "lua", "-v")
if ok then
  io.write(result.stdout)
  io.stderr:write(result.stderr)
else
  io.stderr:write(tostring(result), "\n")
  os.exit(1)
end
```

Each success returns `ok`, `code`, `stdout`, `stderr`, `events` and `data`.
Process failures raise a table with the same fields plus `message`. The
adapter uses code -1 when no child status is available. For JSON commands
`data` holds the single document or terminal event payload. The original
bytes remain in `stdout`, including JSON nulls that Lua represents as nil.
Raw commands such as run and exec leave data nil.

## Inspect locks and build artifacts

Load these modules directly. An optional final options table accepts
`directory` to select a project.

| Module | Operations |
| --- | --- |
| `require("moonstone.lock")` | `export()`, `verify({target = "aarch64-macos"})`, `graph()`, `profiles()`, `profile(id)`, `packages()`, `package(name)`, `realizations()`, `realization(hash)` |
| `require("moonstone.store")` | `list()`, `path(spec)`, `verify()` |
| `require("moonstone.registry")` | `list()`, `add(name, url)`, `remove(name)`. Edits return raw output. |
| `require("moonstone.artifact")` | `hash(path)`, `create(out, entries)` |

```lua
local artifact = require("moonstone.artifact")
artifact.create("source.tar.gz", {
  {path = "main.lua", source = "src/main.lua", mode = "0644"}
})
print(artifact.hash("source.tar.gz").stdout)
```

## Runtime boundaries

The generated [metadata and variant modules](PROJECT_ENVIRONMENT.md) work
without launching processes. Quaver can specialize known scalar reads.
The tables remain snapshots for the current Lua process after a sync.

Operations require a matching Moonstone executable and `io.popen`. The
adapter starts through a shell with hex-encoded arguments, then launches
Moonstone with literal argv. Only run trusted project code and keep
`MOONSTONE_CLI` pointed at a trusted binary. Calls are synchronous, with
no interactive stdin, a 16 MiB limit per output stream and a nesting limit
of 12. Encoded command lines are limited to 7,900 bytes on Windows and
120,000 elsewhere. OS limits also apply. For a server, interactive tool,
or live progress, use `moon exec -- <tool> ...` directly. Use the CLI for
publication, setup, and commands outside this API.
