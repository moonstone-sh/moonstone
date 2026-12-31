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
echo "PASS: SIGKILL after and NoSpaceLeft before every publication rename"
