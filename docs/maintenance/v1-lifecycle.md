# Moonstone v1 readiness review

Scope is the Lua entry point branch based on 0.12.0. The measurements below describe development builds. Release qualification requires fault injection on each supported platform.

## First five minutes

A new project should take three commands. A trusted checkout should take two.

```sh
moon init hello --no-git
cd hello
moon sync
moon run src/main.lua
```

For a checkout use `moon sync --locked` and the documented Lua entry point. Running must never resolve a package, download an interpreter or silently switch to a parent environment. A missing profile is a maintainer decision. See [lock portability](../lock-portability.md).

## Command surface

Walking the ordinary --help tree found 25 top-level names and 57 leaves. 49 leaves mention --json. That count excludes contextual registry operations, aliases and delegated help. It does not establish that every JSON response is complete, stable or safe to retry.

| Intent | Existing surface | v1 recommendation |
| --- | --- | --- |
| Start or change a project | init, add, remove, set | Show these in the first screen of help. Preview the affected target and lock change before a broad update. |
| Reproduce and run | sync, run, exec | Keep explicit sync, file execution and arbitrary tool execution distinct. Retain -C. |
| Understand and repair | list, env, doctor, version | State what failed, which project was selected and the least destructive recovery action. |
| Integrate with the shell | setup, completions | Optional. Never require them to run a checkout. |
| Develop locally | link, build | Keep host-dependent operations explicit. Report local inputs in portability diagnostics. |
| Inspect contracts | manifest, lock, provision | Preserve read APIs. Retire legacy script inspection only after the migration window. |
| Publish and administer | artifact, registry, store, index, cache, config, self | Move out of beginner help. Measure cost before extracting a second executable. |

Remove a feature only once its job has a tested replacement. In particular, directory selection replaces Orbit dispatch. Explicit path dependencies replace implicit membership. Lua or CI selects the projects to sync. See [workspace migration](../orbit-migration.md).

## State transitions and release gates

| State | Expected behavior | Evidence or remaining gate |
| --- | --- | --- |
| No project | Identify the search root and suggest init or -C | Test nested repositories and invocation from outside the tree. |
| Manifest only | List files without executing code. Run must request sync. | Unsynced child with a working parent now covered by run_semantics.sh. |
| Manifest changed | Refuse an incompatible projected interpreter. | Tested Lua 5.4 to LuaJIT. A changed dependency graph with an unchanged interpreter still needs a projection fingerprint. |
| No matching lock profile | Locked replay fails without mutation. | Two-home test covers missing target, missing cache and offline replay. |
| Foreign profile available | Check only that profile. Leave host projection alone. | Cross-locking arbitrary build commands requires a matching runner. |
| Building or downloading | Bound waits, propagate cancellation and clean temporary outputs. | Exercise stalled network, blocked child, cancellation and retry under terminal, pipe, JSON and quiet modes. |
| Publishing | Recover either the previous complete generation or the new generation. | The staged publisher has simulated recovery tests. Concurrent readers and power loss remain separate gates. |
| Ready | Repeated sync should reuse a verified generation. | The disposable benchmark measures a warm no-change sync. File existence alone is insufficient evidence. |
| Corrupt or interrupted | Identify the affected artifact or projection and preserve unrelated cached work. | Inject interrupted writes, missing files, bad metadata and concurrent writers in isolated fixtures. |
| Running | Preserve arguments, exit status and the chosen project. | Test paths, symlink escape, flags, Unicode, exit codes and LuaJIT. Execute native target tests on each supported OS. |

## Highest priority engineering changes

1. **Protect the last working environment.** The branch now takes a nonblocking writer lock, checks the starting inputs and stages publication under `.moonstone/sync-stage`. The next sync can report `sync.recovered`. Tests in `src/cli/commands/sync_publication.zig` model interrupted renames, revisions changed during resolution, writer contention and failed lock replacement. The publication suite in `tests/scripts/test-sync-publication.sh` passed fresh-process recovery after SIGKILL following each of four renames and injected NoSpaceLeft before each rename. Still test filesystem power loss and launchers invoked while promotion is in progress. Readers can encounter a short gap during environment replacement. A recovery journal does not guarantee that concurrent readers see a single atomic snapshot.
2. **Separate cancellation from presentation.** Exercise stalled metadata, artifact transfer and build subprocesses with `tests/scripts/test_sync_cancellation.py`. Require the caller to learn whether publication already occurred. Include cancellation during replay, retry, and a bounded shutdown deadline in native platform tests.
3. **Make repair observable.** A row in the store index or a working interpreter path is insufficient proof of a complete projection. Record the selected profile, environment fingerprint, prior and resulting revision, completed stage and recovery action. Keep fast checks separate from full payload verification. Never suggest clearing the entire store as the first repair.
4. **Test the machine contract.** Classify each invocation as a single JSON document, a stream of events, or child-owned output. Require a stable error identifier, status and retry guidance. Check exactly one terminal event for streams on success, cancellation and failure. Never interleave progress with program stdout. Provide read-only command discovery without executing project code.

## Machine checks

Run these against the exact binary under review. The second command requires registry access to provision Lua 5.4 in an isolated Moonstone home.

```sh
python3 tests/platform/machine_contract.py zig-out/bin/moon
python3 tests/platform/machine_contract.py zig-out/bin/moon --online
```

Both passed on the development build on Apple Silicon macOS. The earlier build emitted two events with sequence 1 on failed locked replay and failed exec. The error also changed the command identity to `command`. The checks now reject those regressions, malformed output, multiple terminal events, unexpected exit status and changes to project intent during failed replay. They exercise a project path containing spaces and a Lua file that would throw if discovery executed it.

The online test compares the `sync.complete` storage revision against `moon lock export --json`. The first publication has no previous revision. Locked replay must report the same revision before and after. Both successful host publications must identify the target, runtime and Lua ABI, confirm projection and report no pending cleanup. A real `cleanup_pending` response means publication committed but follow-up cleanup remains.

| Invocation | Consumer behavior |
| --- | --- |
| `version --json`, `init --json`, `run --list --json`, `sync --json` | Read one event per line. Check the contract, run identity, sequence, command label and final terminator. A nonterminal ERROR can describe one failed check. |
| `manifest export --json` | Parse one versioned manifest document on success. |
| `env --json` | Parse one environment document on success. An unsynced project returns an error event instead. |
| `run scripts/test.lua --json` | Lua receives the literal `--json` argument and owns stdout. Use the process exit status. |
| `exec --json -- lua …` | Stop parsing events at the terminator. The `executing` result precedes process handoff. Arbitrary child bytes follow and the process can still fail. |

Remaining schema work includes specifying empty payload types, normalizing retry guidance, and distinguishing setup errors from subprocess exits. Do not route raw exec events to a shared log without reviewing the arguments they contain.

## Disposable runners

Use a trusted preparation step and a dedicated cache for each trust domain. Start from a clean checkout with a matching lock profile, then run `moon sync --locked --offline` followed by `moon run src/main.lua`. Offline mode controls registry access. It does not constrain arbitrary Lua, subprocesses or native materializers. Keep network policy, filesystem permissions, resource limits and credential isolation at the OS boundary.

### Measurements

One Apple Silicon Mac, Zig 0.16.0 ReleaseSmall, 4,905,896-byte development binary based on 0.12.0. This baseline predates the latest publisher and event-stream changes. Each case used a fresh Moonstone home, Lua 5.4.9, one online preparation and 21 new workspaces sharing that case's store. All 84 workspaces passed offline locked sync, offline check, Lua execution and another locked sync with unchanged lock bytes. Dependency probes actually loaded the modules. Tool startup was measured separately using `moon exec -- ballad --help`.

Each time pair is median / nearest-rank p95 in milliseconds including process startup. Disk sizes are allocated KiB from `du -sk`. Preparation includes dependency addition where applicable and has only one sample per case.

| Case | Prepare ms | Fresh replay | Check | Lua run | Repeat sync | Workspace KiB | Prepared home KiB |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| Lua only | 1,867 | 22.96 / 24.04 | 22.78 / 23.75 | 5.70 / 6.38 | 23.02 / 23.69 | 48 | 4,012 |
| argparse 0.7.2-1 | 6,681 | 20.76 / 23.31 | 23.09 / 23.54 | 6.09 / 7.03 | 23.08 / 23.56 | 48 | 5,800 |
| LuaFileSystem 1.9.0-1 | 6,646 | 23.01 / 23.73 | 23.07 / 23.44 | 5.52 / 6.04 | 22.98 / 23.25 | 48 | 5,844 |
| Ballad 0.5.2 tool | 13,269 | 41.42 / 44.27 | 23.38 / 26.67 | 6.05 / 7.23 | 45.44 / 62.41 | 92 | 13,160 |

Ballad help took 384.55 / 532.70 ms. This includes tool initialization and does not isolate Moonstone dispatch. Profile the two separately before attributing the cost. No-op replay cost roughly as much as fresh projection. Investigate a verified generation reuse path before adding another executable. Measure peak memory, bytes written and a prebuilt Ballad release alongside the next benchmark.

```sh
zig build -Doptimize=ReleaseSmall -p /tmp/moon-small
for scenario in runtime pure native tool; do
  python3 benchmarks/disposable.py /tmp/moon-small/bin/moon --case "$scenario" --samples 21
done
```

The benchmark prints one JSON document per case including the seed lock digest. Registry contents can change between runs. Compare timings only for equivalent closures, platforms and build modes. The native case needs Zig on PATH. A warm offline timing excludes downloads and compilation. With 21 trials, p95 omits the slowest observation. A separate one-workspace smoke run took 295.27 ms to start Lua, so the median is unsuitable as a first-use latency guarantee. The benchmark also reports maxima to expose such outliers.

### Pruning and runner lifetime

Each shared home grew by 84 KiB across 21 new workspaces. Moonstone registers projects by absolute path in `project_registry.zig`. The per-project receipt explains why a runner that creates many temporary workspaces should also measure registration growth after those directories disappear.

The online contract test observed zero pruning candidates for a synchronized project, one after moving its directory, and zero after `moon -C moved sync --locked --offline`. It used only `moon store prune --dry-run`. A valid lock at an unregistered path cannot protect a cached artifact. Re-register moved projects before pruning. A cache with no active checkouts can lose the only offline copy needed by the next job.

Before scheduling unattended pruning, require an explicit cache retention policy for prepared profiles, protection for in-flight publications, and evidence that stale receipts can be reclaimed without deleting live references. Include foreign lock profiles, linked artifacts and globally selected runtimes. Never let an ephemeral job prune a shared store used by other jobs.

## Ecosystem migration gates

- Directory dispatch replaces named selection. Remove member records after mapping local dependencies to explicit paths. Ballad 0.5.2 needs the [child dispatch patch](../orbit-migration.md) for parent builds. The integration fixture covers a child path containing spaces, report identity, cache invalidation and rejection of ambiguous names.
- A source scan found `[scripts]` in 22 tracked Hydronium 0.8.2 manifests. This includes examples. A declaration alone does not prove active use. Trace callers in CI, generated projects and release automation before switching binaries. The Ballad `moonstone.run` adapter passes its script value straight to `moon run`, so a named shell task requires migration even after child dispatch is fixed.
- Keep a compatibility CLI available for unmigrated generators. Verify a fresh project, its watch loop, release packaging and a clean offline replay against the candidate. Preserve legacy manifest data until the last required consumer has migrated.

A separate runner earns its place if it materially reduces startup, storage or exposed capabilities. It should accept a prepared profile, verify cached artifacts and run an explicit Lua file. Exclude resolution, command materializers, publishing, global configuration changes and self-update. Reuse the full CLI's profile validation and projection logic. Hiding help entries alone does not remove capabilities.
