#!/usr/bin/env bash
# Supply the released CLI as MOON_012 and the candidate as MOON_BIN.
set -euo pipefail
repo=$(cd "$(dirname "$0")/../.." && pwd)
next=${MOON_BIN:-"$repo/zig-out/bin/moon"}
old=${MOON_012:?Set MOON_012 to the absolute path of Moonstone 0.12.0}
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
cd "$work"
"$old" init . --no-sync --no-git --name root
"$old" init child --no-sync --no-git --name local-child --kind lib
echo 'return 42' > child/src/answer.lua
cat >>moonstone.toml <<'TOML'
[[orbits.member]]
name = "local-child"
path = "child"

[[dependencies]]
name = "local-child"
constraint = "0.1.0"
role = "runtime"
TOML
"$old" sync
grep -q 'source_kind = "workspace"' moonstone.lock
before=$(cksum moonstone.lock)
if "$next" sync --locked --json >log; then exit 1; fi
grep -q 'error.LegacyOrbitManifest' log
# Remove only the membership declaration. The package name is still present.
awk '/^\[\[orbits.member\]\]/{skip=1} /^\[\[dependencies\]\]/{skip=0} !skip' moonstone.toml >new.toml
mv new.toml moonstone.toml
for flag in --locked --check --offline; do
  if "$next" sync "$flag" --json >log; then exit 1; fi
  grep -q 'error.LegacyOrbitLock' log
  test "$(cksum moonstone.lock)" = "$before"
done
"$next" add path:child --no-sync
"$next" sync --update
"$next" sync --locked --offline
echo 'assert(require("answer")==42)' >verify.lua
"$next" run verify.lua

export PATH="$(dirname "$next"):$PATH"
mkdir -p scripts apps
cp "$repo/examples/multi-project/scripts/sync.lua" scripts/
for app in api worker; do
  "$next" init "apps/$app" --name "$app" --no-sync --no-git
  "$next" -C "apps/$app" sync --offline
done
"$next" run scripts/sync.lua
"$next" init apps/broken --name broken --no-sync --no-git
mv apps/api apps/previous
mv apps/broken apps/api
if "$next" run scripts/sync.lua >out 2>&1; then exit 1; fi
grep -q 'Failed: moon -C apps/api' out
echo 'PASS: legacy manifest, previous lock, explicit path, Lua orchestration and failure'
