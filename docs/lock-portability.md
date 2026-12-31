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

## Refreshing the host environment

Newly solved v3 profiles include an optional `requirements_hash` of the direct dependency declarations, independent of declaration order. It lets a clean checkout detect removals even when the lock still contains every remaining dependency. After changing the declarations, run `moon sync` to resolve the active profile before trying `--locked`. Older profiles keep their previous replay checks and gain the field when resolved again.

On the host, `moon sync --check --offline` compares the projected profile and direct requirements with the active lock profile and manifest. A dependency added or removed with `--no-sync` can leave working links to an older set of packages. Run `moon sync` to apply the changes. Adding a profile for another target leaves the host check unaffected.

Environments created before Moonstone recorded the profile revision need a one-time refresh. With a current v3 lock and cached artifacts, run `moon sync --locked --offline` and then `moon sync --check --offline`. For an older lock format, run `moon sync` to migrate it. The check itself never updates the environment.

## Limits observed in practice

- A Lua 5.4 project resolved Lua 5.4.9 for both `aarch64-macos` and `x86_64-linux-gnu`. Locked replay in a second home preserved both profiles and left the lock byte-for-byte unchanged.
- The Moonstone website's dependencies include command materializers. Generating an x86-64 Linux profile from ARM64 Linux stopped with `CannotCrossLockCommandMaterializer` for Meteorite and Hydronium Ink Lab. The matching Linux target stage succeeded with target-local Moonstone and a native Zig compiler for LuaRocks extensions. A cross compiler alone cannot run arbitrary target commands.
- Live path and link dependencies require local sources and cannot be realized for a foreign profile. Prefer published artifacts for portable releases. A local link registration stays on the developer's machine.
- A successful profile check does not prove that a native extension loads, an executable starts, or a packaged application includes every runtime file. Test those operations on the target.

## Reproduce native replay

Use Zig 0.16.0 and Python 3.11 or newer. The integration test needs public registry access during generation and initial replay. It uses temporary Moonstone homes and executes the downloaded Lua interpreter.

```sh
zig build
bash tests/upstream/lock_portability.sh
```

The shell entry point runs the same Python test as Native Lifecycle. On Windows, use `python tests/platform/lock_replay.py`. To share the exact candidate between machines, generate it once in a new directory and transfer both files in that directory unchanged.

```sh
python3 tests/platform/lock_replay.py --author portable-project
# On the receiving machine, build Moonstone for that host, then run
python3 tests/platform/lock_replay.py --consume portable-project
```

The author adds profiles in sequence. Every addition must retain earlier profile records and leave the host environment in place. The CI author runs on Ubuntu x86-64. Its artifact contains only the manifest and generated lock. Consumers replay those same bytes on Linux GNU x86-64 and ARM64, macOS Intel and Apple Silicon, and Windows x86-64 GNU. An extra Ubuntu job runs the musl-built CLI. Moonstone maps Linux hosts to GNU runtime profiles, so that job gives no evidence of Lua compatibility on a musl-only distribution.

The consumer starts with an empty store. Offline replay must fail there. Online locked replay installs the host runtime and executes Lua 5.4. The Lua process calls `require("moonstone").list()` to verify the generated module and its CLI bridge. A foreign profile with uncached artifacts must fail its own check while the host check succeeds. The consumer warms that foreign profile and repeats its replay offline. Finally, a fresh checkout uses the warm store to install and execute Lua offline. Every locked operation must preserve the lock bytes.

The test deliberately omits the supported `aarch64-freebsd` profile. Both `--check` and `--locked` must report the missing profile before and after host installation, leaving the lock, environment directory identity and environment metadata unchanged. This checks rejection only. The test does not execute a FreeBSD runtime, run on RISC-V or Windows ARM64, or cover native package builds.
