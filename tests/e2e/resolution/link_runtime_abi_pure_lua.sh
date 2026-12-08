#!/usr/bin/env bash
set -euo pipefail

# Test: a pure-Lua path dependency resolves across Lua ABIs
# - A LuaJIT (ABI 5.1) project depends on a Lua 5.4 `bin` working tree by path.
# - The tree is pure Lua, so its declared interpreter does not bind consumers,
#   just as a registry portable-source artifact (lua_abi "") does not.
# - Fresh resolution, locked replay and the projected module all work.
# - The tree's own tool dependency does not join the consumer's closure.
# - The same tree with a compiled Lua C module under src/ is still refused.

if [[ -z "${MOONSTONE_HOME:-}" ]]; then
    source "${PROJECT_ROOT}/tests/scripts/install_synthetic.sh"
fi

WORKDIR="$(mktemp -d /tmp/moonstone-link-abi-pure-lua.XXXXXX)"
trap "echo kept $WORKDIR" EXIT
mkdir -p "$WORKDIR/linked/src/pure_linked" "$WORKDIR/linked-tool/src" "$WORKDIR/app"

# The linked tree's own tool dependency serves its development only; like a
# registry build (which never publishes tool roles), it must stay out of the
# consumer's closure.
cat >"$WORKDIR/linked-tool/moonstone.toml" <<'TOML'
manifest_version = 2

[package]
name = "linked-dev-tool"
version = "0.1.0"
kind = "lib"
TOML
cat >"$WORKDIR/linked-tool/src/linked_dev_tool.lua" <<'LUA'
return true
LUA

cat >"$WORKDIR/linked/moonstone.toml" <<'TOML'
manifest_version = 2

[package]
name = "pure-linked"
version = "0.8.1"
kind = "bin"

[interpreter]
name = "lua"
version = "5.4"
abi = "5.4"

[scripts]
hello = 'lua -e "print(\"hello\")"'

[[dependencies]]
name = "linked-dev-tool"
constraint = "path:../linked-tool"
registry = "path"
role = "tool"
TOML

cat >"$WORKDIR/linked/src/pure_linked/init.lua" <<'LUA'
return { name = "pure-linked" }
LUA

cat >"$WORKDIR/app/moonstone.toml" <<TOML
manifest_version = 2

[package]
name = "luajit-consumer"
version = "0.1.0"
kind = "bin"

[interpreter]
name = "luajit"
version = "2.1.1783773675"
abi = "5.1"

[[dependencies]]
name = "pure-linked"
constraint = "path:../linked"
registry = "path"
role = "runtime"

[[registries]]
name = "synthetic"
resolver = "moonstone"
path = "${SANDBOX_DIR}/registry"
TOML

echo "━━━ fresh resolution accepts the pure-Lua 5.4 tree from a 5.1 project ━━━"
if ! (cd "$WORKDIR/app" && moon sync >"$WORKDIR/sync-output" 2>&1); then
    echo "expected a pure-Lua path dependency to resolve across Lua ABIs" >&2
    cat "$WORKDIR/sync-output" >&2
    exit 1
fi
test -L "$WORKDIR/app/.moonstone/env/share/lua/5.1/pure_linked" \
    || test -e "$WORKDIR/app/.moonstone/env/share/lua/5.1/pure_linked/init.lua"
(cd "$WORKDIR/app" && moon exec -- lua -e 'assert(require("pure_linked").name == "pure-linked"); assert(jit, "expected LuaJIT")')
if grep -q 'linked-dev-tool' "$WORKDIR/app/moonstone.lock"; then
    echo "a linked tree's tool dependency leaked into the consumer lock" >&2
    exit 1
fi
test ! -e "$WORKDIR/app/.moonstone/env/share/lua/5.1/linked_dev_tool.lua"

echo "━━━ locked replay accepts it too ━━━"
rm -rf "$WORKDIR/app/.moonstone"
if ! (cd "$WORKDIR/app" && moon sync >"$WORKDIR/replay-output" 2>&1); then
    echo "expected locked replay of a pure-Lua path dependency to succeed" >&2
    cat "$WORKDIR/replay-output" >&2
    exit 1
fi
(cd "$WORKDIR/app" && moon exec -- lua -e 'assert(require("pure_linked").name == "pure-linked")')

echo "━━━ a compiled Lua C module keeps the tree ABI-bound (locked replay) ━━━"
: >"$WORKDIR/linked/src/pure_linked/core.so"
rm -rf "$WORKDIR/app/.moonstone"
if (cd "$WORKDIR/app" && moon sync >"$WORKDIR/native-replay-output" 2>&1); then
    echo "expected locked replay to refuse a native tree with another Lua ABI" >&2
    exit 1
fi
grep 'linked package pure-linked@0.8.1 requires Lua ABI 5.4, but the root project selected ABI 5.1' "$WORKDIR/native-replay-output"

echo "━━━ ... and fresh resolution ━━━"
rm -f "$WORKDIR/app/moonstone.lock"
if (cd "$WORKDIR/app" && moon sync >"$WORKDIR/native-output" 2>&1); then
    echo "expected fresh resolution to refuse a native tree with another Lua ABI" >&2
    exit 1
fi
grep 'linked package pure-linked@0.8.1 requires Lua ABI 5.4, but the root project selected ABI 5.1' "$WORKDIR/native-output"
grep 'If this is a development CLI tool, add it with --tool instead.' "$WORKDIR/native-output"
