#!/usr/bin/env bash
set -euo pipefail
PROJECT_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)"
export PATH="$PROJECT_ROOT/zig-out/bin:$PATH"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
mkdir "$work/project"
cd "$work/project"
moon init . --empty --name run-test --no-git --no-sync
test -z "$(moon run --list)"
mkdir -p scripts/nested src
touch scripts/z.lua scripts/nested/a.lua scripts/not.txt src/main.lua src/helper.lua
echo 'error("outside")' > ../outside.lua
ln -s ../../outside.lua scripts/escape.lua
cat >>moonstone.toml <<'TOML'

[scripts]
old = "touch ran"
shell = { shell = "touch ran" }
TOML
expected=$(printf '%s\n' scripts/nested/a.lua scripts/z.lua src/main.lua)
test "$(moon run --list)" = "$expected"
moon run --list --json | python3 -c '
import sys, json
events = [json.loads(line) for line in sys.stdin]
assert [event["kind"] for event in events] == ["START", "RESULT"]
assert events[-1]["terminator"]
assert events[-1]["data"]["scripts"] == sys.argv[1].splitlines()
' "$expected"
for task in old shell; do
    if moon run "$task" >message 2>&1; then exit 1; fi
    grep -q 'moon exec' message
done
test ! -e ran
for file in missing.lua ../outside.lua "$PWD/src/main.lua" scripts/escape.lua; do
    if moon run "$file" >message 2>&1; then exit 1; fi
    grep -q 'project' message
done
if moon run --list src/main.lua; then exit 1; fi
echo 'PASS: discovery, migration guidance and path containment'
