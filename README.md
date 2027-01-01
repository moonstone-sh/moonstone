# Moonstone

Moonstone is a cross-platform Lua runtime manager and package manager written in
[Zig](https://ziglang.org). It resolves dependencies into deterministic,
runtime-aware project environments backed by a content-addressed store.

## Quick start

For a trusted checkout with a committed lock, use the entry point from
the project's README.

```bash
moon sync --locked
moon run src/main.lua
```

`moon --help` shows the seven everyday commands. Use `moon --help all`
for diagnostics, automation and administration.

To start a new project and add dependencies, run these in an empty directory.

```bash
moon init . --name my-app --kind script --interpreter lua@5.4
moon add inspect
moon add rocks:lua-cjson   # LuaRocks resolver
moon sync
```

Run a script or invoke a command in the project environment:

```bash
moon run src/main.lua
moon exec -- lua src/main.lua
```

Use `-C` or `--directory` to select a project from another directory:

```bash
moon -C ./my-app sync
moon --directory ./my-app run src/main.lua
```

Install runtimes separately from choosing the active one:

```bash
moon add --global luajit@2.1
moon use luajit@2.1
moon store list --interpreters
moon env
```

`moon remove --global RUNTIME@VERSION` removes an unused installed runtime.
It refuses removal while a known project or the global selection references it.

Use `moon -C apps/server sync` or `moon -C apps/server exec -- lua main.lua`
to work in another project. Each directory owns its dependencies and lock.
Use explicit path dependencies for local libraries. See the
[workspace migration guide](docs/orbit-migration.md) and
[command workflows](docs/CLI_WORKFLOWS.md).

## Operational model

- `moonstone.toml` is the project manifest. It declares metadata, the selected
  Lua interpreter and dependencies. Lua entry points live in project files.
- `moonstone.lock` records the exact resolution, including package artifacts,
  hashes, target profiles, runtime ABI, and materialization details.
- `[package].moonstone` in the manifest (e.g. `">=0.12"`) states the Moonstone
  versions a project supports, and the lockfile records the Moonstone that
  wrote it, so an older Moonstone stops with a clear message. See
  [Moonstone version requirements](docs/USAGE.md#moonstone-version-requirements).
- The global content-addressed store keeps immutable artifacts under the
  Moonstone data directory. Projects share these artifacts rather than copying
  them into each project.
- `moon sync` creates or updates `.moonstone/env/`, a project-local projection
  of the locked interpreter, libraries, modules, and binaries.

The store is shared; the environment is project-specific. Use Moonstone
commands to change either one rather than editing `.moonstone/env/`, the store,
or the lockfile by hand. See [sharing locks across platforms](docs/lock-portability.md).

## `run` and `exec`

`moon exec -- <command> [args...]` is the primitive projected process runner. It
sets the project environment, including executable and Lua module paths, before
starting the command.

Use the [typed Lua API](docs/LUA_API.md) to run tools, sync child projects and inspect locks from Lua.

`moon run src/main.lua` runs a project-relative Lua file. Use `moon run --list`
to discover conventional entry points. For a different project use
`moon -C apps/www run scripts/build.lua`. See [migrating scripts](docs/CLI_WORKFLOWS.md#script-arguments).

## Runtime and ABI

Moonstone treats PUC Lua and LuaJIT runtimes as first-class packages. Native Lua
modules are checked against the selected runtime ABI and target. Switching, for
example, from Lua 5.4 to LuaJIT changes the ABI profile, so incompatible native
artifacts are not reused until `moon sync` resolves or rebuilds them.

On Windows, environment projections prefer symbolic links and fall back to
copying when links are unavailable. Developer Mode or symbolic-link privilege
avoids the copy overhead.

## Where to go next

- [Documentation map](docs/README.md) for architecture, usage, platforms, and
  protocol references
- [Usage guide](docs/USAGE.md) for package and registry workflows
- [Contributing](CONTRIBUTING.md) for project status and maintainer guidance
- [Moonstone 0.4 Upgrade Guide](https://moonstone.sh/docs/guide/v0-4/) for
  migration details

## Status and license

Moonstone is pre-1.0 alpha. APIs, registry contracts, lockfile details, and CLI
behavior may evolve.

Licensed under Apache License 2.0.
