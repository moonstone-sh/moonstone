#!/usr/bin/env bash
set -euo pipefail

# Test: top-level -C / --directory changes project resolution without leaking
# into child command arguments or requiring the caller to change directories.

PROJECT_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)"
MOON_BIN="${PROJECT_ROOT}/zig-out/bin/moon"
WORKDIR="$(mktemp -d /tmp/moonstone-directory-option.XXXXXX)"
trap 'rm -rf "$WORKDIR"' EXIT

mkdir -p "$WORKDIR/project"
cat > "$WORKDIR/project/moonstone.toml" <<'TOML'
manifest_version = 2

[package]
name = "directory-option-test"
version = "0.1.0"
kind = "script"

[interpreter]
name = "lua"
version = "5.4"
abi = "5.4"
TOML
mkdir -p "$WORKDIR/project/scripts"
touch "$WORKDIR/project/scripts/check.lua"

"$MOON_BIN" -C "$WORKDIR/project" manifest export --json | grep -q '"name":"directory-option-test"'
"$MOON_BIN" --directory="$WORKDIR/project" run --list --json | grep -Fq '"scripts":["scripts/check.lua"]'

echo "━━━ ✓ global directory option passed ━━━"
