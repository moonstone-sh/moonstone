# Adding a Package to Moonstone

Library packages (`kind = "lib"`) are the most common additions to the registry.

## 1. Pure Lua Libraries

If a library contains only `.lua` files, it is platform-independent.

### Constraints
- **Target**: Use `target = "native"` or `target = "any"`.
- **ABI**: Specify the minimum compatible `lua_abi` (e.g., `lua51`, `lua54`, or `luajit`).

### Descriptor Example
```toml
[package]
name = "inspect"
version = "3.1.3"
kind = "lib"

[[artifact]]
target = "native"
lua_abi = "lua54"
url = "https://..."
hash = "b3:..."
format = "tar.zst"

[artifact.provides]
lua_module = [
  { name = "inspect", path = "inspect.lua" }
]
```

## 2. Native C Modules

Native modules require specific target triples or a source fallback.

### Strategy 1: Prebuilts
Provide artifacts for common triples:
- `x86_64-linux-gnu`
- `aarch64-macos`
- `x86_64-windows-msvc`
- `aarch64-windows-gnu`

### Strategy 2: Source Fallback (Recommended)
Always provide a `target = "source"` artifact to ensure the package works everywhere.

```toml
[[artifact]]
target = "source"
lua_abi = "lua54"
# ... hash and url ...

[artifact.materialize]
kind = "native-cmodule"
strategy = "zig-cc"
input.sources = ["src/mylib.c"]
output.module = "mylib"
output.path = "mylib.so"
```

### Strategy 3: Built with cargo, one artifact per target
A Rust crate declared with `[[build.lua_cmodule]]` is built by `moon sync` in a
working tree and by `moon build --target T` for releases. Archive each target's
output, describe every archive as its own `[[artifacts]]` entry in one
descriptor, and publish them together with repeated `--artifact` flags. See
[Lua C modules built by cargo](PROJECT_ENVIRONMENT.md#lua-c-modules-built-by-cargo).

### Pure-Lua libraries

A source-only Lua library should normally publish **one package version** with
one portable `target = "source"` artifact. Do not publish a separate semantic
release just for Lua 5.1, 5.2, 5.3, 5.4, 5.5, or LuaJIT. When the source
artifact omits `lua_abi`, Moonstone treats it as ABI-agnostic and records the
consumer's selected runtime profile and exact materialization in that project's
lockfile.

Ballad's `moonstone.registry.source_package` produces this shape by default;
it is the right publishing path for a library containing only portable `.lua`
source. Add explicit ABI- and target-scoped artifacts only when a package ships
native modules, bytecode, or other runtime-specific generated output. A source
fallback remains the portable recovery path when such a package can be built
locally.

The same rule applies to a working tree consumed with `path:` or `link:`. Its
`[interpreter]` says where the tree's own scripts and binaries run; when the
tree is pure Lua, a project on another ABI can still depend on it (for example,
a LuaJIT project on a Lua 5.4 `bin` checkout), and its `src/` modules are
projected as usual. A tree is bound to its declared ABI when it carries native
code: a `[build]` table, `[provides] native_lib`, or a compiled Lua C module
(`.so`, `.dylib`, `.dll`) under `src/`. Such a tree is refused with
`linked package … requires Lua ABI …` unless it is a `tool` dependency, which
runs on its own interpreter. Only the tree's runtime-facing dependencies
(`runtime`, `helper`, `optional`, `external`) join the consumer's closure;
its `dev`, `build` and `tool` dependencies stay its own, as in its registry
build.

## 3. Verification

Before publishing, test your package locally:

1. Create a local registry directory.
2. Add your `package.toml` and blob.
3. Run `moonstone index rebuild <dir>`.
4. Point your `moonstone.toml` to the local registry:
   ```toml
   [[registries]]
   url = "file:///path/to/local/registry"
   ```
5. Try adding it:
   ```bash
   # Default role is runtime
   moon add mypackage

   # Or specify a role explicitly
   moon add mypackage --role runtime
   moon add mypackage --dev
   moon add mypackage --tool
   moon add mypackage --helper
   moon add mypackage --external
   moon add mypackage --optional
   ```

See [Dependency Roles](DEPENDENCY-ROLES.md) for the full role taxonomy and [Glossary](GLOSSARY.md) for term disambiguation.

## 4. For the Brave: Manual Submission

If you prefer to bypass the interactive wizard and have already prepared a `package.toml` (or `package.json`), you can use the **Manual Mode** on the [Registry Wizard](/create/wizard/):

1. Go to the **Identity** step.
2. Click **"Brave Mode: Upload Manifest"**.
3. Select your `package.toml`.
4. The wizard will automatically parse your manifest and populate all subsequent steps (Version, Artifact, Storage).
5. Review the imported data in the final step and click **Publish**.

This is the fastest way to register multiple artifacts or complex packages with custom materialization rules.
# Adding a Runtime to Moonstone

A runtime package provides a Lua environment (e.g., PUC Lua, LuaJIT). Runtimes are unique because they are the foundation for all other packages.

## Importing Local Runtime Installations

Some runtimes are distributed as host-specific applications rather than source trees or simple archives. Moonstone should not hardcode those formats in core. Instead, use an ecosystem importer tool that normalizes the input and then registers a Moonstone runtime artifact.

For LÖVE, use `moonstone/love-importer`:

```bash
moon add --global --tool moonstone:moonstone/love-importer
moon exec --global -- love-importer import ~/Downloads/love-11.5-macos.zip --version 11.5
```

The importer produces `moonstone/love@11.5`, with `files/bin/love` and runtime metadata suitable for:

```toml
[[dependencies]]
name = "moonstone/love"
constraint = "11.5"
role = "runtime"
```

See [LÖVE + Moonstone](LOVE.md) for the full game workflow.

## 1. Build Process

To ensure portability, always use `zig cc` for compilation.

### Step 1: Compile for a Target
For PUC Lua 5.4.7:
```bash
make CC="zig cc -target x86_64-linux-gnu" \
     AR="zig ar rcu" \
     RANLIB="zig ranlib" \
     MYCFLAGS="-fPIC -O2 -DLUA_USE_LINUX" \
     MYLIBS=""
```

### Step 2: Organize the Layout
Moonstone expects a standard "install" structure:
```
artifact/
├── bin/
│   ├── lua
│   └── luac
├── include/
│   ├── lua.h
│   ├── luaconf.h
│   └── ...
└── lib/
    └── liblua.a
```

### Step 3: Compute the Content Hash
Generate a Blake3 hash of the directory content (deterministic sort):
```bash
# Example logic (implemented in runtime-pipeline.py)
# 1. Walk files in sorted order
# 2. Update hasher with relative path and file bytes
```

### Step 4: Package the Blob
Compress into a `tar.zst` archive:
```bash
tar -I zstd -cf lua-5.4.7-x86_64-linux.tar.zst -C artifact .
```

## 2. Descriptor Format (`package.toml`)

```toml
[package]
name = "lua"
version = "5.4.7"
kind = "runtime"
description = "PUC Lua 5.4.7"

[[artifact]]
target = "x86_64-linux-gnu"
lua_abi = "lua54"
url = "https://registry.moonstone.sh/blobs/b3/...tar.zst"
hash = "b3:..."
format = "tar.zst"

[artifact.provides]
runtime = ["lua"]
bin = ["lua", "luac"]
headers = ["lua.h", "lauxlib.h", "lualib.h"]
native_lib = ["lua"]
```

## 3. Source-Based Runtimes (Universal Support)

To support architectures not officially prebuilt, provide a `target = "source"` artifact.

### Requirements
- Must include a `materialize` section using the `command` materializer.
- Client must have `zig` installed to build from source.

Example:
```toml
[[artifact]]
target = "source"
lua_abi = "lua54"
url = "https://registry.moonstone.sh/blobs/b3/...src.tar.zst"
hash = "b3:..."
format = "tar.zst"

[artifact.materialize]
kind = "command"
command = "make"
args = ["CC=zig cc", "all"]
collect.bins = [
  { name = "lua", path = "src/lua" }
]
# ... other collections
```

When Moonstone encounters `target = "source"`, it builds the runtime locally using the host's `zig cc`.
# Dependency Roles

Moonstone classifies every dependency by **role**. The role determines how the dependency is resolved, materialized, and exposed to the project environment.

## The `moon add` API

When adding a dependency, you can declare its role explicitly:

```bash
# Canonical --role flag
moon add acme/inspect --role dev
moon add acme/comptime-gen --role tool
moon add org/sqlite-helper --role helper
moon add nvim-lua/plenary.nvim --role external

# Convenience aliases (each maps to the corresponding role)
moon add acme/inspect --dev          # same as --role dev
moon add acme/comptime-gen --tool    # same as --role tool
moon add org/sqlite-helper --helper  # same as --role helper
moon add nvim-lua/plenary.nvim --external       # same as --role external
moon add nvim-telescope/telescope.nvim --optional # same as --role optional
```

If no role is specified, the default is **runtime**.

## Available Roles

| Role      | Meaning |
|-----------|---------|
| `runtime` | Production dependency. Bundled/exported by default. |
| `dev`     | Development-only dependency (tests, fixtures). |
| `tool`    | Executable used during build/export/test workflows. |
| `helper`  | Runtime executable used internally by the package. |
| `external`    | External runtime dependency expected to be provided by the host. |
| `optional`| Optional external runtime integration. |

### Optional dependencies

The `--optional` flag sets both `role = "optional"` and `optional = true` on the dependency entry:

```bash
moon add nvim-telescope/telescope.nvim --optional
```

This produces in `moonstone.toml`:

```toml
[[dependencies]]
name = "nvim-telescope/telescope.nvim"
constraint = "*"
role = "optional"
optional = true
```

## Environment Scope Projection

Roles prevent contamination. Moonstone does not dump every dependency into one global `PATH`, `LUA_PATH`, or `LUA_CPATH`.

- **Runtime scope** — `runtime` libraries and modules
- **Dev scope** — `dev` libraries available to test/build commands
- **Tool scope** — `tool` executables (e.g., Ballad, formatters). Their libraries stay in the tool's own scope, never in the project's `share/lua`; `env/bin/<tool>` applies that scope from any caller. See [`PROJECT_ENVIRONMENT.md`](PROJECT_ENVIRONMENT.md#binaries-carry-their-own-scope).
- **Helper scope** — `helper` executables available to the runtime package
- **External/Optional slots** — metadata only; not linked into the output closure

Projected modules are symlinks into the store or into a linked working tree, so
a package cannot locate its own installation directory with
`debug.getinfo(1, "S").source`. Moonstone exports each projected package's real
root as `MOONSTONE_PACKAGE_ROOT_<NAME>`; a locally developed package can also
declare its own native libraries with `[[provides.native_lib]]`. Both are
described in [`PROJECT_ENVIRONMENT.md`](PROJECT_ENVIRONMENT.md).

## Semantic Manifest Edits

The canonical storage form is explicit `[[dependencies]]` records. Tools that
need to inspect or alter a project should use Moonstone's semantic JSON API
instead of reconstructing TOML sections:

```bash
moon manifest export --json
moon manifest apply --json --force < request.json
```

The request carries the manifest `storage_revision` and bounded domain
operations. It cannot address arbitrary TOML paths, which keeps project edits
transactional and independent of storage formatting.

## Moonstone version requirements

A project can state which Moonstone versions it supports with `moonstone` in
`[package]`:

```toml
[package]
name = "my-app"
version = "0.1.0"
kind = "script"
moonstone = ">=0.12"
```

The value is a version requirement in the dependency constraint syntax
(`">=0.12"`, `">=0.12, <0.14"`, `"^0.12"`). Every command that locates the
project (`sync`, `run`, `exec`, `env`, `add`, `remove`, `build`, `list`,
`doctor`, `set`, `manifest`, `registry`, `orbit`) checks it first, before it
reads the rest of the manifest, so a Moonstone that is too old stops with:

```text
Error: project 'my-app' requires Moonstone >=0.12 ([package].moonstone in moonstone.toml), but this is Moonstone 0.11.7.
Next: Update Moonstone with `moon self update --apply`, then retry.
```

An installation managed by a package manager (e.g. Homebrew) is told to update
through it instead. The field is optional and is a range, not a pin: Moonstone
never installs another version by itself. A development build compares as the
release version it reports in `moon version`, without its `-dev+...` suffix. A
value that is not a version requirement fails with
`InvalidMoonstoneRequirement`. `moon manifest export --json` reports the
requirement as `project.moonstone`.

### The Moonstone that wrote `moonstone.lock`

`moonstone.lock` records the Moonstone version that last changed its content:

```toml
lockfile_version = 3
generated_by = "0.12.0"
```

`generated_by` is not part of any realization hash. Re-resolving to the same
content with a different Moonstone leaves the lockfile byte for byte as it was,
so the field changes only when the lock itself does, and a lockfile from before
the field gains it only when its content next changes. `moon lock export
--json` reports it as `generated_by`. The lockfile stays at
`lockfile_version = 3`.

When a Moonstone cannot read a lockfile (for example a realization hash it
computes differently, or a `lockfile_version` it does not know) and the
lockfile names a later `generated_by`, or has a `lockfile_version` above the
ones it reads, it says so instead of reporting only the low-level error:

```text
Error: moonstone.lock was written by Moonstone 0.12.0; this is Moonstone 0.11.7, which cannot read it (RealizationHashMismatch).
Next: Update Moonstone with `moon self update --apply`, then retry.
```

A lockfile that this or an earlier Moonstone wrote keeps its original error.
JSON output carries both cases as `requires_newer_moonstone`; see the
[NDJSON protocol](CLI_NDJSON_PROTOCOL.md#43-moonstone-too-old).

### Older Moonstones

Moonstone 0.11.7 and earlier read neither field and ignore both: they neither
enforce `[package].moonstone` nor explain a lockfile by its `generated_by`, so
the check protects a project from the first Moonstone that has it onwards. An
older Moonstone that rewrites `moonstone.toml` (`moon add`, `moon set`,
`moon registry add`) drops `moonstone` from `[package]`, and one that rewrites
`moonstone.lock` drops `generated_by`.
# Global Tools

Global tools are Moonstone packages installed into a shared tools project instead of the current project. They are useful for ecosystem commands such as `moonstone/love-importer` that you want to run from anywhere.

## Install a Tool Globally

```bash
moon add --global --tool moonstone:moonstone/love-importer
```

`--global` switches into Moonstone's global tools environment and `--tool` records the dependency with tool role semantics. Tool binaries get isolated runtime metadata just like project-local tools.

## Run a Global Tool

```bash
moon exec --global -- love-importer --help
moon exec --global -- love-importer import ~/Downloads/love-11.5-macos.zip --version 11.5
```

`moon exec --global` runs inside the global tools environment and still applies per-tool runtime scopes from `.moonstone/env/bin-runtime/<bin>/env.toml`.

## Command Execution & Argument Boundaries (`moon exec`)

`moon exec` spawns programs inside the resolved project (or global) environment:

```bash
moon exec [options] -- <command> [args...]
```

### Argument Boundary Rules

- **Mandatory `--` Boundary**: `--` is a required, single-purpose separator between Moonstone's own options (`--global`, `--json`, `--dev`, `--prod`, etc.) and `<command>`. All Moonstone options must precede it. Moonstone no longer infers the boundary from argument position — omitting `--` before `<command>` is a parse error, not a fallback.
- **Forwarding After `--`**: once the mandatory `--` is seen, Moonstone transfers ownership of every remaining argument to `<command>` without interpreting them, including any further `--` the command's own argument grammar needs (e.g. `docker run x -- y`) — Moonstone never guesses and never drops one. `moon exec -- docker run x -- y` gives `docker` exactly `run x -- y`. The same mandatory `--` also escapes a hyphen-leading command name, e.g. `moon exec -- -strange-program arg`.
- **Direct Execution**: Arguments are passed directly via `spawn` array boundaries (`child.argv`) without shell string re-assembly, preserving exact argument boundaries.
- **Orbit selection**: `moon --orbit NAME exec [flags] -- <command> [args...]` uses the same executor and boundary rules in a declared child. `moon --orbit NAME run <script> [args...]` uses the ordinary named-script grammar. Global selectors precede the command and are never parsed from child arguments.

### Shell Completion

`moon completions bash|zsh|fish` generates a completion script that, once past `<command>` on an `exec` line (including `--orbit NAME exec`), delegates entirely to whatever completion is registered for that command — Moonstone doesn't need to know anything about `docker`, `hydronium-create`, or any other tool to complete their own arguments correctly. This uses each shell's own real mechanism for "a wrapper whose tail is another command" (the same one `env`, `sudo`, `time`, and `nice` use): bash's `complete -F`-registered function lookup, zsh's `_normal -p` (as used by zsh's own `_precommand`), and fish's `complete -C`. Before delegating, the moon-managed bin directory (`moon env --paths`) is added to `PATH` for that one completion call, so a tool only materialized there — not on the ambient shell `PATH` — is both completable as a command name and resolvable by whatever it delegates to.

If nothing is registered yet for the target command — the common case for a project-scoped tool that was never installed system-wide, so nothing ever ran the usual one-time shell setup for it — moon asks the binary itself for its own bridge script (`<binary> --__moonstone-complete-script <shell> <name>`, the Moonstone completion convention — Clingy's `docs/COMPLETION_PROTOCOL.md` documents the two-endpoint contract any tool in any language can implement) and `eval`s it before delegating — a real, one-time-per-shell-session registration using the tool's own tested rendering code, not a protocol client moon maintains itself. A command that answers neither endpoint just falls back to generic PATH-based command-name completion, same as always.

The bash and zsh integrations, including the lazy-registration path, are exercised directly against real registered and real lazily-registered commands (see `tests/e2e/commands/completions_delegate.sh`); the fish one is written from documented fish semantics but not exercised against a live fish session.

See [LÖVE + Moonstone](LOVE.md) for a complete `love-importer` workflow.

## User Configuration Overrides

Use a dedicated configuration file for an isolated invocation, CI job, or
private registry profile:

```bash
moon --config-file ./ci/moonstone.toml sync
moon --config-file ./ci/moonstone.toml registry internal: sync
```

`--config-file` is applied before command dispatch and is inherited by spawned
Moonstone processes. Its `[paths]`, `[network]`, and `[registries]` settings
therefore affect the complete command invocation. `[paths].home_directory`
derives isolated data and cache directories without changing the shell's
`MOONSTONE_HOME`.

Use typed configuration commands for supported settings; these preserve all
unrelated TOML content, including registry declarations:

```bash
moon config get network.timeout
moon config get network.timeout --default
moon config set network.timeout 15
moon config unset network.timeout
```

`moon config show` remains the broad diagnostics view. `get`, `set`, and
`unset` complete supported setting names and validate their value type.

Registry targets combine user `config.toml` and project `moonstone.toml`
registries, with project entries taking precedence when names collide. Use a
trailing colon for administrative operations:

```bash
moon registry init --file ./packages --name internal
moon registry internal: sync
moon registry internal: publish --descriptor package.toml --artifact app.tar.gz
# one descriptor, one archive per target
moon registry internal: publish --descriptor package.toml --artifact app-linux.tar.gz --artifact app-macos.tar.gz
moon registry internal: doctor
```

## Where Global Tools Live

By default, the global tools project lives at:

```text
~/.local/share/moonstone/projects/global-tools
```

The path follows Moonstone data directory rules:

- `MOONSTONE_DATA` wins when set.
- `MOONSTONE_HOME` maps data to `$MOONSTONE_HOME/data`.
- `XDG_DATA_HOME` maps data to `$XDG_DATA_HOME/moonstone`.
- Otherwise Moonstone uses `~/.local/share/moonstone`.

Inside that project, Moonstone creates a normal project environment:

```text
global-tools/
  moonstone.toml
  moonstone.lock
  .moonstone/env/
    bin/
    bin-runtime/
```

Do not edit `.moonstone/env` or the global store manually. Use Moonstone commands.

## Remove a Global Tool

Global tools are stored as tool-role dependencies, so remove them with `--global --tool`:

```bash
moon remove --global --tool moonstone/love-importer
```

Use `--link` for global link registry entries:

```bash
moon remove --global link:my-linked-package
```

`--bin` remains a deprecated alias for project tool dependencies, but new commands should use `--tool`.

## Relationship to Project Tools

Project-local tool:

```bash
moon add --tool moonstone/ballad
moon exec -- ballad --help
```

Global tool:

```bash
moon add --global --tool moonstone:moonstone/love-importer
moon exec --global -- love-importer --help
```

Use project-local tools when a project needs a pinned version in its lockfile. Use global tools for developer utilities that should be available from any directory.
# LÖVE + Moonstone

Moonstone treats LÖVE as a runtime package. A LÖVE game stays in the normal development shape (`main.lua`, `conf.lua`, `src/`, `assets/`), while Moonstone puts the imported `love` binary on `PATH` and Ballad handles release exports.

## 1. Install the Importer as a Global Tool

`love-importer` is the translation boundary between host-specific LÖVE downloads and Moonstone's normalized runtime artifacts.

```bash
moon add --global --tool moonstone:moonstone/love-importer
moon exec --global -- love-importer --help
```

Global tools are described in [Global Tools](GLOBAL_TOOLS.md).

## 2. Import a Local LÖVE Runtime

Download the official macOS zip or provide a normalized root with `bin/love`.

```bash
moon exec --global -- love-importer inspect ~/Downloads/love-11.5-macos.zip
moon exec --global -- love-importer import ~/Downloads/love-11.5-macos.zip --version 11.5
```

On macOS, downloaded apps may carry Gatekeeper quarantine attributes. The importer does not silently bypass them. If you have verified the download and want the staged copy to avoid repeated prompts, opt in:

```bash
moon exec --global -- love-importer import ~/Downloads/love-11.5-macos.zip \
  --version 11.5 \
  --clear-quarantine
```

Expected result:

```text
Imported LÖVE runtime

name:       moonstone/love
version:    11.5
target:     darwin-aarch64
lua_api:    love-11
lua_abi:    lua-5.1
artifact:   b3:<hash>
path:       <moonstone-store-path>

provides:
  runtime love@11.5
  bin love -> bin/love
```

The store artifact is self-contained and exposes `files/bin/love`. macOS app imports stage the app under `files/libexec/love.app` and make `files/bin/love` point inside the artifact.

## 3. Create a LÖVE Project

```bash
moon init my-game --name my-game --template love
cd my-game
```

The template creates:

```text
my-game/
  moonstone.toml
  main.lua
  conf.lua
  partiture.lua
```

The generated manifest includes the imported runtime and a dev script:

```toml
manifest_version = 2

[[dependencies]]
name = "moonstone/love"
constraint = "11.5"
role = "runtime"

[scripts]
dev = "love ."
export = "moon exec -- ballad play partiture.lua"
```

Sync and run the normal LÖVE dev loop:

```bash
moon sync
moon run dev
```

`moon run dev` executes `love .` from the project root. You do not need to run from `dist/love-root` during development.

## 4. Add LuaRocks Dependencies

LÖVE 11.x uses a Lua 5.1-compatible API/ABI, so Moonstone resolves compatible Lua modules for the selected LÖVE runtime.

Example with a pure-Lua dependency:

```bash
moon add rocks:inspect
moon sync
```

Use it from `main.lua`:

```lua
local inspect = require("inspect")

local player = { x = 80, y = 120, hp = 3 }

function love.draw()
  love.graphics.print("Player: " .. inspect(player), 20, 20)
end
```

For C modules, Moonstone must have/build modules compatible with the LÖVE Lua 5.1 ABI.

## 5. Export with Ballad

Add Ballad as a project tool so the `export` script can resolve `ballad` from the project environment:

```bash
moon add --tool moonstone/ballad
moon sync
moon run export
```

The generated `partiture.lua` uses Ballad's LÖVE plugin:

```lua
local ballad = require("ballad")

return ballad.partiture(function(p)
  local moonstone = p:use(ballad.plugins.moonstone)
  local love = p:use(ballad.plugins.love)
  local project = moonstone.project({ root = "." })
  local app = love.layout(project, {
    main = "main.lua",
    conf = "conf.lua",
    include = {
      "main.lua",
      "conf.lua",
      "src/**",
      "assets/**",
    },
  })

  p.sink.directory(app, { out = "dist/love-root", file_graph = true })
  p.sink.artifact(love.pack(app, { name = project.name }), {
    out = "dist/" .. project.name .. ".love",
  })
end)
```

Development remains `moon run dev`; release packaging is Ballad's job.

## Layering Rule

- `love-importer` knows LÖVE installation formats.
- Moonstone core knows runtime artifacts and project environments.
- Ballad knows export/release layouts.
- LÖVE projects stay normal: `love .` from the project root.

## Portable file hashing for build tools

`moon artifact hash -- <file>` streams a file through BLAKE3 and prints its
64-character lowercase digest. It works without a system `b3sum` executable.
For automation, use `moon artifact hash --json -- <file>`:

```json
{"contract":"moonstone:artifact-hash:v1","bytes":5,"b3":"b3:ea8f163db38682925e4491c5e58d4bb3506ef8c14eb78a86e908c5624a67200f"}
```

This example hashes the five bytes `hello`. Missing or unreadable files fail
with a nonzero exit status; callers must never substitute an empty cache key.
