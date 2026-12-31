# Sharing a Moonstone lockfile across platforms

Commit one generated `moonstone.lock` with a profile for each supported combination of target, interpreter and Lua ABI. A v3 profile references the package realizations chosen for that combination. The target includes the operating system, CPU architecture and, where relevant, the system ABI. Linux GNU and macOS builds of the same Lua release can have different artifact hashes.

A teammate with a matching profile can run `moon sync --locked`. If their profile is missing, the command fails. An ordinary `moon sync` can resolve a new profile within the manifest constraints, so its versions can differ from those a teammate selected earlier. Review the resulting lock diff before merging.

## Prepare a second target

Start in a Lua project on the author's machine. This example adds a Linux x86-64 GNU profile from an Apple Silicon Mac.

```sh
moon sync
moon sync --target x86_64-linux-gnu
moon lock profile list --json
moon lock verify --target x86_64-linux-gnu --json
moon sync --target x86_64-linux-gnu --locked
moon sync --locked
git diff -- moonstone.lock
```

Foreign sync materializes packages in the store and records a profile. It leaves the Mac environment in place. Running a program with `moon exec` still exercises the host build. Run the application's tests on Linux before claiming Linux support.

For packages that need a target-local build, start a matching Linux runner from the current candidate lock and run `moon sync` there. Carry its generated lock back to the branch. Add platforms in sequence so concurrent jobs cannot overwrite each other's profiles. After changing the manifest, refresh each affected profile before validating the full matrix. Use `--update` only when deliberately resolving again within constraints.

## Verify on each runner

```sh
moon sync --locked
moon sync --check
git diff --exit-code -- moonstone.lock
```

Use a fresh Moonstone home in at least one job to exercise downloads and source rebuilds. After warming that home, `moon sync --locked --offline` tests whether the cached inputs suffice. A lock pins resolution, but a clean runner may still need access to archives, source packages and compilers.

- `moon lock verify --target … --json` checks the lock contract and profile. It does not install packages.
- `moon sync --check` checks the selected profile's dependencies and local artifact inventory. Host checks also inspect the projected environment. With a foreign `--target`, an uncached artifact is a check failure even if another machine can download it.
- Released v0.12.0 checked artifacts from every profile and ignored the requested target during `--check`. It could reject a healthy host after locked replay or accept an absent foreign profile. The fix in this checkout scopes checks to the requested v3 profile. On older clients, use explicit locked replay in each runner as the release gate.

## Limits observed in practice

- A Lua 5.4 project resolved Lua 5.4.9 for both `aarch64-macos` and `x86_64-linux-gnu`. Locked replay in a second home preserved both profiles and left the lock byte-for-byte unchanged.
- The Moonstone website's dependencies include command materializers. Generating an x86-64 Linux profile from ARM64 Linux stopped with `CannotCrossLockCommandMaterializer` for Meteorite and Hydronium Ink Lab. The matching Linux target stage succeeded with target-local Moonstone and a native Zig compiler for LuaRocks extensions. A cross compiler alone cannot run arbitrary target commands.
- Live path and link dependencies require local sources and cannot be realized for a foreign profile. Prefer published artifacts for portable releases. A local link registration stays on the developer's machine.
- A successful profile check does not prove that a native extension loads, an executable starts, or a packaged application includes every runtime file. Test those operations on the target.

## Reproduce the two-home test

Build the CLI using Zig 0.16.0, then run the opt-in registry test from the repository root. It uses disposable directories and needs registry access.

```sh
zig build
bash tests/upstream/lock_portability.sh
```

The test checks missing-profile rejection, a second target, locked replay with and without network access, and a consumer whose store initially contains only the host runtime. All lock changes go through Moonstone.
