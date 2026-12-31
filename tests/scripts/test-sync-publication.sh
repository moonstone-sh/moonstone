#!/usr/bin/env bash
# POSIX fault injection for the four publication renames. There are no fault
# injection switches in the shipped binary.
set -euo pipefail
cd "$(dirname "$0")/../.."
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
zig build-exe --dep publication -Mroot=tests/helpers/sync_publication_fault.zig \
    -Mpublication=src/cli/commands/sync_publication.zig -femit-bin="$work/probe"
for mode in kill full; do
    for boundary in 1 2 3 4; do
        (
            mkdir "$work/$mode-$boundary"
            cd "$work/$mode-$boundary"
            touch .sync-fault-fixture
            status=0
            ../probe "$mode" "$boundary" || status=$?
            if [[ "$mode" == kill ]]; then
                [[ "$status" == 137 ]]
                ../probe recover "$boundary"
            else
                [[ "$status" == 0 ]]
                ../probe recover 0
            fi
        )
    done
done
# Kill a fresh recovery process too. For interrupted rollback, env/new was
# already visible but the old lock still owned the project.
for point in 1 2 3 4; do
    (
        mkdir "$work/recovery-$point"
        cd "$work/recovery-$point"
        touch .sync-fault-fixture
        boundary=3
        if [[ "$point" -gt 2 ]]; then boundary=4; fi
        status=0
        ../probe kill "$boundary" || status=$?
        [[ "$status" == 137 ]]
        status=0
        ../probe interrupt-recovery "$point" || status=$?
        [[ "$status" == 137 ]]
        ../probe recover "$boundary"
    )
done
echo "PASS: publication SIGKILL and NoSpaceLeft, rollback and cleanup SIGKILL"

# Optionally exercise CLI recovery before it tries to parse the probe's
# intentionally synthetic lock contents. No network or shared store needed.
if [[ -n "${MOON_BIN:-}" ]]; then
    moon="$(cd "$(dirname "$MOON_BIN")" && pwd)/$(basename "$MOON_BIN")"
    export MOONSTONE_HOME="$work/home"
    for boundary in 3 4; do
        (
            "$moon" init "$work/cli-$boundary" --name recovery --no-sync --no-git
            cd "$work/cli-$boundary"
            touch .sync-fault-fixture
            status=0
            ../probe kill "$boundary" || status=$?
            [[ "$status" == 137 ]]
            if "$moon" sync --check --offline --json >check.json; then exit 1; fi
            grep -q '"value":"error.SyncRecoveryRequired"' check.json
            [[ -d .moonstone/sync-stage/previous/old ]]
            if "$moon" sync --locked --offline --json >retry.json; then exit 1; fi
            action=rolled_back
            if [[ "$boundary" == 4 ]]; then action=committed; fi
            grep -q '"value":"sync.recovered".*"action":"'"$action"'"' retry.json
            [[ ! -e .moonstone/sync-stage ]]
            ../probe recover "$boundary"
        )
    done
    echo "PASS: read-only CLI check and observed rollback and commit events"
fi
