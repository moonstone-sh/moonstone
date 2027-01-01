#!/usr/bin/env bash
set -euo pipefail
repo="$(cd "$(dirname "$0")/../../.." && pwd)"
bin="${MOON_BIN:-$repo/zig-out/bin/moon}"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
cd "$work"
"$bin" init child --name child --no-sync --no-git
"$bin" -C child sync
echo 'for i = 1, #arg do print("[" .. arg[i] .. "]") end' >child/args.lua
expected=$(printf '[first]\n[two words]')
test "$("$bin" -C child run args.lua first "two words")" = "$expected"
test "$("$bin" -C child exec -- lua args.lua first "two words")" = "$expected"
test "$("$bin" -C child exec -- lua args.lua -- --)" = "$(printf '[--]\n[--]')"
