#!/usr/bin/env bash
# Explicit path dependencies remain local after a checkout moves. A neighboring
# project with the same name cannot silently supply an ordinary registry spec.
set -euo pipefail
repo=$(cd "$(dirname "$0")/../../.." && pwd)
moon=${MOON_BIN:-"$repo/zig-out/bin/moon"}
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
cd "$work"
"$moon" init app --name consumer --no-git --no-sync --interpreter lua@5.4
"$moon" init app/packages/local --name explicit-path-probe --kind lib --no-git --no-sync --interpreter lua@5.4
mkdir -p app/packages/local/src
echo 'return "from path"' >app/packages/local/src/probe.lua
echo 'print(require("probe") .. "!")' >app/src/main.lua

"$moon" -C app sync
if "$moon" -C app add --offline --no-sync explicit-path-probe >lookup.log 2>&1; then
    echo "Registry dependency unexpectedly resolved to an unregistered checkout" >&2
    exit 1
fi
grep -q 'explicit-path-probe' lookup.log
"$moon" -C app add path:packages/local
test "$("$moon" -C app run src/main.lua)" = "from path!"
grep -Fq 'source = "packages/local"' app/moonstone.lock
mv app moved
"$moon" -C moved sync --locked --offline
test "$("$moon" -C moved run src/main.lua)" = "from path!"
echo 'PASS: explicit local dependency, no implicit membership, relocated lock replay'
