# Recovering interrupted sync publication

A normal `moon sync` acquires a project writer lock and processes an interrupted
publication before parsing the lockfile. To replay an existing profile without
network access, use `moon sync --locked --offline`. For inspection only, use
`moon sync --check --offline`. The check reports `SyncRecoveryRequired` when it
finds a prepared publication or an orphaned backup. It never performs recovery.

## Interpreting the result

With `--json`, a `sync.recovered` status names the recovery action. A later
resolution or build can still fail. Read the terminal event for that outcome.

| Action | Meaning |
| --- | --- |
| `discarded` | Only scratch files remained. No prepared journal or previous generation was present. |
| `rolled_back` | The last promotion had not committed. The old environment was restored, or an incomplete first projection was removed. |
| `committed` | The new environment was already live. When a lock replacement was requested, the published bytes matched the journal. |

A successful `sync.complete` with `cleanup_pending=true` means that publication
finished and cleanup needs another attempt. If `InvalidSyncJournal` appears,
stop other writers and preserve the manifest, lockfile and the full project
`.moonstone` directory, including the staged and previous generations. Check
the filesystem and compare with a trusted project backup. Do not remove the
journal, edit a lock by hand or purge the shared store. A separate clean
checkout with a trusted lock can be synchronized while inspecting the original.
Unknown journal formats, including unversioned development snapshots, are
retained for inspection.

## Commit points and limits

A host sync prepares its candidate under `.moonstone/sync-stage/env`. Before
moving the live directory the writer records whether an old environment existed
and, when replacing the lock, the BLAKE3 digest of its new bytes. The journal
starts with `1:0` or `1:1` and optionally carries 64 hexadecimal characters.
The writer parks the old projection in `previous` and promotes the candidate.
A locked replay that leaves the lock unchanged commits at that promotion.
A replacement commits at the rename of `next.lock` to `moonstone.lock`.
Foreign target updates only replace the lock.

During recovery, a missing pending lock requires a matching published lock.
An impossible combination of staged, live and previous directories stops
recovery before any of them is removed. Cleanup retains the journal until
the previous directory is gone. Interrupted rollback and cleanup can resume.

This protocol covers process interruption and failed filesystem operations.
Readers may observe a gap between directory renames. A machine power loss
can reorder metadata writes. These tests do not establish power-loss durability
or a single atomic snapshot for concurrent readers.

## Verification

From the repository root with Zig 0.16 on PATH, run

```sh
zig test src/cli/commands/sync_publication.zig
zig build
MOON_BIN="$PWD/zig-out/bin/moon" bash tests/scripts/test-sync-publication.sh
```

The POSIX helper runs only in disposable fixtures. It injects a failed rename
or kills the process at each publication boundary, then interrupts rollback
and cleanup in fresh processes. Setting `MOON_BIN` adds read-only checks and
CLI event assertions using a synthetic lock that intentionally fails parsing
after recovery.
