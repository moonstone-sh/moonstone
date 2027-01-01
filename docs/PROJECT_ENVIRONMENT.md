# The project environment

Use the [typed Lua API](LUA_API.md) to run tools, sync child projects and inspect locks from Lua.

`moon sync` builds `.moonstone/env` from the resolved dependency graph. This
document describes what that directory physically contains, because two of its
properties are observable from inside a running Lua program and have surprised
package authors: dependencies are projected as **symlinks**, and a package
therefore cannot locate its own installation directory from
`debug.getinfo(1, "S").source`.

The environment is derived state. It is rebuilt from `moonstone.lock` and the
store, and deleting it is always safe.

## Layout

```text
.moonstone/env/
  env.toml                 runtime identity, target flavor, projected package roots
  dependencies.toml        the projected closure, for tooling
  bin/                     public and tool binaries (links, or launchers; see below)
  bin-deps/<name>/env.toml     a binary's own scope: its closure's module paths
  bin-runtime/<name>/env.toml  the same, for a binary on another interpreter
  libexec/<namespace>/<name>/  whole-package mounts, for stable references
  libexec/<name>/          namespace-less packages, and compatibility aliases
  share/lua/<version>/     Lua modules            → LUA_PATH
  share/lua/<version>/moonstone/  generated: target, project, variants
  share/lua-tools/<version>/  tool modules, for the language server only (on no search path)
  lib/lua/<version>/       Lua C modules          → LUA_CPATH
  lib/native/              loadable native libraries → host loader path
```

`moon exec`, `moon run`, and `moon env` all project the same variables:
`PATH`, `LUA_PATH`, `LUA_CPATH`, the host's native-library search variable
(`LD_LIBRARY_PATH`, `DYLD_FALLBACK_LIBRARY_PATH`, or `PATH` on Windows), and one
`MOONSTONE_PACKAGE_ROOT_*` variable per projected package, and
`MOONSTONE_TARGET` (the environment's flavor id; see below).

## Binaries carry their own scope

A binary from a `tool` dependency (or a public binary of a package) has its own
closure: the libraries it requires and, possibly, an interpreter other than the
project's. That closure is written to `bin-deps/<name>/env.toml`, or
`bin-runtime/<name>/env.toml` for an isolated interpreter, and is **not**
projected into the project's `share/lua/` or `lib/lua/`: project code, and any
host that reads the environment (an editor, a game engine), sees only the
project's own `runtime`, `dev`, and `helper` dependencies. Tool modules are
linked into `share/lua-tools/<version>/` instead, which is on no search path;
the `.luarc.json` that `moon init` writes lists it in `workspace.library`, so
the language server still completes a tool's API (for example in a build
script that `require`s it under `moon exec -- <tool>`). A `.luarc.json` written by
an earlier version needs `".moonstone/env/share/lua-tools/<version>"` added to that
list by hand.

On Linux, macOS, and the BSDs, a binary that needs its scope (Lua modules or an
interpreter) is projected as a small generated `sh` launcher instead of a
link. The launcher applies the same environment `moon exec -- <name>` applies: the
binary's scope first, then the project environment, then whatever the caller
already had (`PATH`, `LUA_PATH`, `LUA_CPATH`, and any `LUA_PATH_5_x` /
`LUA_CPATH_5_x` the caller set). The tool therefore behaves the same whether it
is started by `moon exec`, by a Lua script, by an editor, or from a shell with `.moonstone/env/bin` on
`PATH`, with or without `moon` installed. The launcher locates the environment
from its own path and references store paths only. Interpreter binaries (`lua`,
`luajit`, `luac`) and binaries without a scope stay links. A path-linked
tool gets the same treatment: the `bin/` scripts of a `kind = "bin"` checkout
become launchers (its interpreter, its `src/` on `LUA_PATH`), and the shim of a
`kind = "script"` checkout runs on the tool's declared interpreter, else the
project's, never on whatever `lua` the caller has on `PATH`. Windows keeps links
or copies: start Windows tools through `moon exec`.

### Native dependencies of a tool on another interpreter

A tool locked to an interpreter with a different Lua ABI than the project's
(Ballad on Lua 5.4 in a LuaJIT project, or a LuaJIT tool in a 5.4 project) gets
its LuaRocks C modules built for its own interpreter: `moon sync` compiles them
with that interpreter's headers and links them into the tool's
`bin-runtime/<name>/env.toml` only. The solver still picks one version per
package; only the realization differs. If only the tool needs the package, it
has a single realization, for the tool's ABI. If the project needs it too, it
has two: the project's, projected into `lib/lua/` as usual, and the tool's,
which stays in the tool's scope. Project code never sees the tool's build.

`moonstone.lock` records a tool's own realization with `scopes`, the tools it
belongs to:

```toml
[[realization]]
name = "luafilesystem"
version = "1.9.0-1"
lua_abi = "5.4"
roles = ["tool"]
scopes = ["moonstone/ballad"]
```

The field is written only when there is such a realization, so other locks
are unchanged. A lock written before 0.11 holds only the project-ABI build of
such a package: `moon sync --locked` refuses it (`LockfileOutOfSync`) and
`moon sync` adds the tool's realization. Moonstone registry packages are not
rebuilt: a tool's native dependency from a registry needs an artifact for the
tool's `lua_abi`.

## Projection is by symlink, one file at a time

Everything under `share/lua/`, `lib/lua/`, `lib/native/`, and `bin/` (except
the launchers above) is a symbolic link to the real file — in the immutable store for a registry
dependency, or in the developer's working tree for a `path:`/`link:`
dependency. Under the module and library trees, directories are recreated and
their contents linked individually rather than one directory being linked
whole, so a consumer sees:

```console
$ ls -la .moonstone/env/share/lua/5.1/hydronium_ink/
drwxr-xr-x  host/
lrwxr-xr-x  init.lua     -> /workspace/hydronium/ink/src/hydronium_ink/init.lua
lrwxr-xr-x  yoga_ffi.lua -> /workspace/hydronium/ink/src/hydronium_ink/yoga_ffi.lua
```

`libexec/<namespace>/<name>` is instead a single directory link to the whole
package.

### `libexec/` names cannot collide

Each package is mounted at a path derived from its full name:
`moonstone/meteorite` at `libexec/moonstone/meteorite`, `hydronium/ballad` at
`libexec/hydronium/ballad`. Packages without a namespace (LuaRocks) keep
`libexec/<name>`. Reference these paths from build scripts and configs.

For compatibility, a namespaced package is also linked at its old flat path
`libexec/<local name>` (or the name its build published its runtime under,
such as `hydronium-create`), but only when exactly one package in the
environment claims that name and it is not a namespace directory. Before
0.5.9 every package was mounted flat, and a later package silently replaced
an earlier one with the same local name (`hydronium/meteorite` vs
`moonstone/meteorite`). Which package a path reached depended on projection
order. A contested flat name is now absent rather than wrong, and `env.toml`
lists it:

```toml
[[libexec_alias_conflict]]
alias = "meteorite"
packages = ["hydronium/meteorite", "moonstone/meteorite"]
```

This is deliberate: an environment that links rather than copies is cheap to
rebuild, shares bytes between projects, and makes an edit in a linked working
tree visible immediately.

The single exception is Windows, where creating a symlink can require a
privilege the user does not hold. When `Dir.symLink` fails there, Moonstone
copies that one projection instead (`isWindowsProjectionSymlinkFallback` in
`src/core/project/linker.zig`). On macOS, Linux, and FreeBSD the projection is
unconditionally symlinks.

### Consequence: `debug.getinfo` reports the link, not the target

Lua's `debug.getinfo(1, "S").source` reports the path that `require` opened,
which is the symlink's own path inside the *consumer's* `.moonstone/env`. It is
not the real file's path.

A package that computes a sibling asset's location relative to its own module
file therefore lands inside the consumer's environment tree:

```lua
-- Works inside the package's own repository. Breaks in every consumer.
local here = debug.getinfo(1, "S").source:sub(2)
local root = here:match("^(.*)/src/mypkg/init%.lua$")
local library = root .. "/native/dist/libmypkg.so"  -- no such file
```

The failure is invisible during development inside the package's own
repository, where nothing is symlinked, and appears only once the package is
consumed from another project.

## Finding your own package root

Moonstone answers this directly rather than leaving each package to resolve
symlinks itself (which would otherwise require `ffi`, a `readlink` subprocess,
or a hardcoded path).

For every non-metadata package projected into the environment, `moon sync`
records the package's **real, symlink-resolved** root in `env.toml`:

```toml
[[package]]
name = "hydronium-ink"
root = "/workspace/hydronium/ink"
projection = "live"
env = "MOONSTONE_PACKAGE_ROOT_HYDRONIUM_INK"
```

and `moon exec`/`moon run`/`moon env --shell` export it:

```lua
local root = assert(os.getenv("MOONSTONE_PACKAGE_ROOT_HYDRONIUM_INK"),
  "hydronium-ink must be run inside its Moonstone project environment")
local library = root .. "/native/dist/libyogacore.so"
```

### Variable naming

The variable name is `MOONSTONE_PACKAGE_ROOT_` followed by the package's
declared coordinate, ASCII-upper-cased, with every character outside `A-Z` and
`0-9` replaced by `_`:

| Package coordinate | Variable |
| --- | --- |
| `hydronium-ink` | `MOONSTONE_PACKAGE_ROOT_HYDRONIUM_INK` |
| `moonstone/ballad` | `MOONSTONE_PACKAGE_ROOT_MOONSTONE_BALLAD` |
| `lua.cjson` | `MOONSTONE_PACKAGE_ROOT_LUA_CJSON` |

That mapping is deterministic but not injective: `a-b/c` and `a/b-c` produce
the same variable. Moonstone refuses to guess which package owns the name and
fails the sync with `PackageRootConflict` instead.

If one coordinate is projected from two different directories, the root is
genuinely unanswerable. Moonstone records nothing for it and exports no
variable, rather than exporting a path that is right half the time. A package
that reads the variable should treat a missing value as "not resolvable here",
not as a guarantee that it will always be present.

### What `root` points at

| `projection` | `root` |
| --- | --- |
| `live` | the `path:`/`link:` dependency's own directory — the tree you edit |
| `store` | the artifact's payload directory in the immutable store |

Both are real directories, not links, so a package does not need to know how it
was installed. A store root is immutable; do not write to it.

`moon env` and `moon env --json` list every recorded root, so the mapping is
inspectable without reading `env.toml`.

### Scope

The variables describe *this* project environment only. They are absent when a
program runs outside `moon exec`/`moon run`, and a package that can also run
outside a Moonstone environment should keep its existing fallback and treat the
variable as the preferred answer rather than the only one.

## Native libraries in a linked working tree

A published artifact declares `native_lib` provisions in its registry
descriptor. A `path:`/`link:` dependency is never published, so it declares them
in its own `moonstone.toml`:

```toml
[[provides.native_lib]]
name = "yogacore"
path = "native/dist/aarch64-macos/libyogacore.dylib"

[[provides.native_lib]]
name = "yogacore-archive"
path = "native/dist/aarch64-macos/libyogacore.a"
linkage = "static"
```

- `path` is relative to the package directory, uses `/`, and may not escape the
  package.
- `linkage` defaults to `shared`. A `shared` entry is linked into
  `.moonstone/env/lib/native/<basename>` and becomes visible to the host loader;
  a `static` entry is retained in the package but never projected.
- The loader-visible basename is the project-wide conflict key, exactly as for
  artifact provisions. Two selected dependencies providing the same filename is
  an error.
- A declared file that does not exist fails the sync with a diagnostic naming
  the path, rather than producing an environment that is quietly missing a
  library.
- There is no target-matrix selection: a `path:` dependency is already pinned to
  one directory on this host, and `moon sync` refuses live sources for a foreign
  target profile anyway. Selecting the right build for the host, if the package
  ships several, is the package's own responsibility.

Moonstone does not rewrite install names or rpaths and does not inspect a
binary's dependency graph. See
[`maintenance/native-library-projection-contract-2026-08-09.md`](maintenance/native-library-projection-contract-2026-08-09.md)
for the full native-library boundary and its explicit non-goals.

## Lua C modules built by cargo

A package whose Lua C module is a Rust crate declares the build in its own
manifest; `moon sync` runs it, so neither the package nor its consumers carry
an install script:

```toml
[[build.lua_cmodule]]
name = "libsql_native"      # the module name `require` sees
builder = "cargo"           # the only builder so far
manifest = "Cargo.toml"     # default; relative to the package, may not escape it
lib = "libsql_native"       # cargo lib target; default: the module name
profile = "release"         # default
```

- Builds run for the project itself and for every `path:`/`link:` dependency
  whose modules are linked to the root. The command is
  `cargo build --manifest-path <pkg>/<manifest> --lib --profile <profile>
  --message-format=json-render-diagnostics`; Moonstone reads the cdylib path
  from cargo's own messages, so cargo's incremental cache decides what is
  rebuilt.
- The result is projected like any C module, at
  `.moonstone/env/lib/lua/<abi>/<name with dots as />.<so|dll>` (macOS uses
  `.so` too, as Lua's default `package.cpath` expects). A name that another
  package also provides is a `ModuleConflict`.
- A failed build stops the sync and names the module, the package and the
  command; cargo's diagnostics stay on stderr. A missing cargo is
  `NativeBuilderNotFound`.
- Published artifacts never build anything: `moon build` produces the files a
  release archives, and the registry carries one artifact per target (below).

`moon build [--target T] [--out DIR] [--json]` runs the same builds for one
target (default: the host) and stages them at
`DIR/<target>/lib/<module path>.<ext>` (default `dist/native`). `--target`
takes a Moonstone target (`x86_64-windows-gnu`, `aarch64-macos`, ...), passed to
cargo as the matching Rust triple; the cross toolchain (linker, C compiler) is
the package's business, through cargo's usual `CARGO_TARGET_<TRIPLE>_LINKER`
and `CC_<triple>` variables. `--json` prints a `moonstone:native-build:v1`
record listing each module and its staged path.

### Per-target artifacts

A release for several targets is one descriptor with one `[[artifacts]]` entry
per target, each with its own archive, `target`, `lua_abi` and provisions.
Resolution picks the entry for the consumer's target and ABI; a foreign lock
profile (`moon sync --target T`) records the entry for `T`. Publish all
archives at once; each must match an entry's hash, and its `url` must be the
content-addressed blob path:

```bash
moon registry --file ./registry publish --descriptor package.toml \
  --artifact libsql-0.2.0-x86_64-linux-gnu.tar.gz \
  --artifact libsql-0.2.0-aarch64-macos.tar.gz
```

Ballad's `registry.native_package` and `registry.release` write such a
descriptor from `moon build` output.

## Type stubs

LuaLS stubs (`---@meta` files) must not sit on the `require` path: a stub named
like a real module would shadow it. A package declares its stub directory:

```toml
[provides]
types = "types"        # or a list: ["types", "more/types"]
```

Each declared directory of the project and of its path/link dependencies, and
each `types/` directory inside a published artifact, is linked to
`.moonstone/env/share/types/<package>/<dir>`. That tree is on neither
`LUA_PATH` nor `LUA_CPATH`; point the editor at it:

```json
{ "workspace": { "library": [".moonstone/env/share/lua/5.1", ".moonstone/env/share/types"] } }
```

A declared directory that does not exist fails the sync (`DeclaredTypesMissing`).

## Flavors: one package for several Luas

A *flavor* is what Lua source can observe about where it runs: the language
(`lua51`…`lua55`, `luajit`, `luau`) and the host os and arch. It is not the C
ABI, which only native modules see and which the store already realizes per
artifact. The flavor's id is `lua54-aarch64-macos`, `luajit-x86_64-linux`,
and so on; `env.toml` records it under `[target]`.

### Variant files

A package can ship one file per flavor for the same module by tagging the
file name with `@<tag>` before the extension:

```text
src/lexlib/lexer.lua             fallback (optional)
src/lexlib/lexer@lua54.lua
src/lexlib/lexer@luajit.lua
src/lexlib/fs@lua51@windows.lua
```

`moon sync` projects exactly one of them as `lexlib/lexer.lua`, so consumers
just `require("lexlib.lexer")`. The tags are:

| dimension | tags | matches |
|---|---|---|
| language | `lua51` `lua52` `lua53` `lua54` `lua55` | that PUC level; `lua51` also matches LuaJIT, less specifically than `luajit` |
| | `luajit` `luau` | that family only (Luau never inherits `lua51`) |
| os | `linux` `macos` `windows` `freebsd` | the host os |
| arch | `x86_64` `aarch64` `riscv64` | the host arch |

Rules:

- A file is a variant only if every tag after `@` is in the table, so an
  unrelated `name@thing.lua` is an ordinary module. `_` is never a separator:
  existing modules such as `parser_luajit.lua` keep their names.
- Tags appear in dimension order (language, os, arch), at most one each.
  `lexer@linux@lua54.lua` fails the sync.
- The winner must be at least as specific as every other matching file on
  each dimension. `fs@lua54.lua` and `fs@linux.lua` both matching is an
  error, not a coin flip: add `fs@lua54@linux.lua` or remove one.
- If nothing matches, the untagged file is used; if there is none, the module
  is absent for that flavor.

Selection happens at link time, so it costs nothing at runtime and needs no
bundler. The package's own files are never renamed: the environment holds a
`lexer.lua` link whose target is `lexer@lua54.lua`.

### The generated `moonstone` modules

Every environment contains a reserved `moonstone` module family. A
dependency that projects its own `moonstone` module fails the sync.

```lua
local moon = require("moonstone")
print(moon.target.id, moon.target.runtime.version)
for _, dep in ipairs(moon.project.dependencies) do
  print(dep.name, dep.version, dep.role)
end
```

The root `moonstone.Module` exposes the same tables as the three direct
imports. LuaLS reads their annotations from the synchronized environment.
Run `moon sync` after upgrading the CLI to refresh those files.

| Field | Type and contents |
| --- | --- |
| `target` | `moonstone.Target` extends `moonstone.Flavor` with a `runtime` record containing string fields `name`, `version` and `abi`. |
| `project` | `moonstone.Project` has `name`, `version`, `kind`, optional `description` and a name-sorted array of `moonstone.Dependency` records with `name`, `version` and `role`. |
| `variants` | `moonstone.Variants` provides the `language_tags`, `os_tags` and `arch_tags` arrays and the functions below. |

A flavor contains `id`, `family`, numeric `level`, `os` and `arch`. The type
distinguishes a build target from a local runtime. Tags, language families,
levels, project kinds and dependency roles use literal unions. Runtime package
names and versions remain open strings. These are editor types, with no
runtime freezing or validation. Treat the tables as immutable.

| Call on `moon.variants` | Result |
| --- | --- |
| `parse(filename)` | A variant with `stem`, `ext` and ordered `tags`, nil for ordinary names, or false plus a message for invalid tag order. |
| `match(candidate, flavor)` | Language, OS and architecture scores at indices 1–3, or nil. A candidate needs only `tags`. |
| `select(candidates, has_base, flavor)` | `"variant"` and an index, `"ambiguous"` and two indices, `"base"`, or `"none"`. Indices start at one. |
| `suffixes(flavor)` | Matching suffix strings in canonical order. |
| `resolve(name, flavor, path?)` | A matching variant filename or nil to allow ordinary loading. Raises on ambiguity. Defaults to `package.path`. |
| `install(flavor?)` | Installs the searcher once. Defaults to the current target and returns no values. |

A project's **own** sources are not projected, so their variants need the
runtime searcher, which probes the tagged names on `package.path`:

```lua
require("moonstone.variants").install()   -- once, in the entry point
require("util.compat")                     -- loads util/compat@lua54.lua on 5.4
```

### Contract for build tools (Quaver)

A bundler that specializes code for a flavor reads:

1. `MOONSTONE_TARGET`: the flavor to build for. `moon exec`/`moon run`
   set it from `env.toml` **unless the caller already set it**, so
   `MOONSTONE_TARGET=lua51-x86_64-linux moon run scripts/build.lua` asks for a flavor other
   than the host's.
2. `moonstone.variants`: the selection rule, in Lua (`parse`, `match`,
   `select`, `suffixes`, `resolve`). It is the same rule as the linker's
   `src/core/platform/flavor.zig`; `tests/lua/variants_spec.lua` and the Zig
   tests share their cases. A tool picks files with it instead of
   reimplementing it.
3. Known scalar fields in `moonstone.target` and `moonstone.project` can
   be specialized for a particular build. For a non-host `MOONSTONE_TARGET`, the tool builds the target
   table from the id (family, level, os, arch) and must not fold
   `target.runtime`, which describes the host interpreter.

Quaver 0.2.0 recognizes a top-level local bound to
`require("moonstone.target")` or `require("moonstone").target`, and the
equivalent project forms. Use a single binding with literal field reads.
A root alias such as `local m = require("moonstone")` is useful for LuaLS
and ordinary execution, but Quaver does not generally specialize `m.target`.
Mutation, shadowing and passing tables to unknown code can prevent folding.
Keep syntax specific to another runtime in a tagged file. Even a branch
that will eventually disappear must parse first.

In a strict flavor build, leave the generated modules external. A bundle
can still import them at runtime. Run it in the matching environment and
rebuild when the selected metadata changes. A dynamic `require(name)`
cannot establish a strict closure. Keep a complete inventory of ordinary
module files for dynamic searchers. Do not infer reachability from the
modules observed in one run.

### Reproduce the module checks

The following integration test provisions Lua 5.1 through 5.5 and LuaJIT 2.1
in a temporary Moonstone home. It requires registry access. Both integration
flags are optional.

```sh
python3 tests/upstream/generated_modules.py zig-out/bin/moon \
  --luals /path/to/lua-language-server --quaver /path/to/quaver-0.2.0
```

The LuaLS check requires diagnostics for deliberate consumer errors and
rejects unexpected warnings. The Quaver check compares actual values from
the source, optimized code and strict mangled bundle for both import styles.
It also checks that unknown cross-runtime metadata stays dynamic and that
a nonliteral import fails strict analysis.
