# Migrating a repository with several Moonstone projects

In Moonstone Next each project has its own manifest, lock and environment.
A directory can be a dependency, a project to run, a build input or all three.
Declare each relationship where it is used. The CLI rejects legacy
`[[orbits.member]]` entries before rewriting a manifest.

## Select a project

Replace `moon --orbit NAME` with `moon -C PATH`. Use the member's old **path**,
which may differ from its name. Start in the repository root.

```sh
moon -C apps/api sync --locked
moon -C apps/api run scripts/test.lua
```

Check that the directory contains its own manifest. CLI discovery can walk
up to a parent when a subdirectory has no manifest. Quote paths with spaces.

## Preserve local dependency choices

1. Before upgrading, record member names and paths. Identify which packages
   were resolved from a member, including transitive imports. A project used
   only to run a command needs no new dependency.
2. Remove the legacy membership table from the source manifest. For each
   consumer, explicitly add the local package relative to that consumer.
   Preserve the dependency role, for example with `--tool` for build tools.
3. If the selected lock profile still refers to a workspace source,
   plain sync and locked replay refuse it. After declaring the new sources,
   refresh the affected profile deliberately and inspect the changes.

```sh
moon add path:packages/parser --no-sync
moon sync --update
git diff -- moonstone.toml moonstone.lock
moon sync --locked --offline
```

An update may change other versions allowed by the manifest. Check the
diff for unexpectedly substituted registry packages. Repeat on the
[appropriate target runners](lock-portability.md). Commit generated locks
with the new manifests. Do not edit locks by hand.

## Coordinate independent projects

Replace `moon sync --all` with separate invocations in CI, or copy
[the Lua example](../examples/multi-project/scripts/sync.lua) to
`scripts/sync.lua` and adjust the two project paths. With all three
lockfiles committed, run these commands at the root.

```sh
moon sync --locked
moon run scripts/sync.lua
```

The example stops on the first failed child. Already completed projects stay
synchronized. Retry the failed project with `moon -C PATH sync --locked`.
The [Lua API](LUA_API.md) passes the paths as individual arguments.
Capture the returned events for structured logs. Keep the project path
alongside each run ID and terminal event.

## Ballad

Use the matching Ballad Next plugin. Replace `moonstone.orbit("api")` with
`moonstone.child("apps/api")`. For a directory with a different basename,
use `moonstone.child("apps/service project", { name = "api" })` to preserve
product identity. The plugin resolves the directory under the parent and
passes it to Moonstone with `-C`. Existing report fields and output paths
remain compatible. Ballad 0.5.2 still uses the retired selector, so migrate
parent pipelines before switching their CI binary.
