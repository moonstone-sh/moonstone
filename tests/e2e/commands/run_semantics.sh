#!/usr/bin/env bash
set -euo pipefail
PROJECT_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)"
export PATH="$PROJECT_ROOT/zig-out/bin:$PATH"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
cd "$work"
moon init . --empty --name semantics-test --no-git --no-sync --interpreter lua@5.4
moon sync
mkdir -p scripts/nested
cat > 'scripts/nested/check args.lua' <<'LUA'
assert(_VERSION == "Lua 5.4")
assert(io.open("moonstone.toml", "r"))
assert(arg[0] == "scripts/nested/check args.lua")
local expected = {"--help", "--json", "--", "", "two words", "$(touch ran)", "λ"}
assert(#arg == #expected)
for i, value in ipairs(expected) do assert(arg[i] == value) end
print("ok")
LUA
args=(--help --json -- '' 'two words' '$(touch ran)' 'λ')
test "$(moon run 'scripts/nested/check args.lua' "${args[@]}")" = ok
test "$(cd scripts && moon run 'scripts/nested/check args.lua' -- "${args[@]}")" = ok
test ! -e ran
echo 'assert(arg[1] == "--"); os.exit(37)' > exit.lua
status=0
moon run exit.lua -- -- || status=$?
test "$status" = 37
echo 'PASS: project Lua, working directory, exact arguments and status'

# An unsynced child must never execute using the parent's environment.
moon init child --empty --no-git --no-sync
echo 'print("wrong interpreter")' > child/check.lua
if moon -C child run check.lua >out 2>&1; then exit 1; fi
grep -q 'moon sync' out
moon set luajit@2.1 --no-sync
if moon run exit.lua >out 2>&1; then exit 1; fi
grep -q 'differs from moonstone.toml' out
echo 'PASS: unsynced child and stale runtime both require explicit recovery'
