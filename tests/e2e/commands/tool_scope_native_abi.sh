#!/usr/bin/env bash
set -euo pipefail

# Contract: a role="tool" dependency that runs on another interpreter than the
# project's gets its native (C module) dependencies realized for its own Lua
# ABI, inside its own scope.
#
# The synthetic registry has lua 5.4.x and a LuaJIT 2.1 stub that only answers
# the runtime probe, so the project is on LuaJIT (ABI 5.1) and the tool on
# lua@5.4.7. Moonstone evaluates rockspecs with the project's interpreter, so
# the stub delegates to the synthetic lua 5.4.7 here
# (MOONSTONE_SYNTHETIC_LUAJIT_DELEGATE); it has no headers, so nothing can be
# built for the project's ABI. The tool depends on a LuaRocks C module that
# only the tool needs:
#
# - `moon sync` builds it once, against lua 5.4.7, and never for the project's
#   ABI; the lock records that realization for ABI 5.4, scoped to the tool.
# - `moon sync --locked` replays it (also after the artifact is purged).
# - env/bin/<tool> and `moon exec <tool>` load the 5.4 module.
# - Nothing of it reaches the project's lib/lua (MS-8 scoping).

PROJECT_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)"
if [[ -z "${MOONSTONE_HOME:-}" ]]; then
    source "${PROJECT_ROOT}/tests/scripts/install_synthetic.sh"
fi

case "$(uname -s)" in
    Linux|Darwin|FreeBSD) ;;
    *)
        echo "SKIP: POSIX tool launchers are not generated on $(uname -s)"
        exit 0
        ;;
esac

MOON_BIN="${PROJECT_ROOT}/zig-out/bin/moon"
WORKDIR="$(mktemp -d /tmp/moonstone-tool-scope-native-abi.XXXXXX)"
REGISTRY="${WORKDIR}/registry"
ROCKS="${WORKDIR}/rocks"
RANDOM_PORT=$(( ( RANDOM % 1000 ) + 9300 ))

MOCK_PID=""
cleanup() {
    [[ -n "${MOCK_PID}" ]] && kill "${MOCK_PID}" 2>/dev/null || true
    rm -rf "${WORKDIR}"
}
trap cleanup EXIT

fail() {
    echo "Fail: $*" >&2
    exit 1
}

# ── a LuaRocks C module served by a local mock LuaRocks server ──────────────
mkdir -p "${ROCKS}/abiprobe-0.1.0"
cat > "${ROCKS}/abiprobe-0.1.0/abiprobe.c" <<'EOF'
#include <lua.h>
#include <lauxlib.h>

static int version(lua_State *state) {
    lua_pushinteger(state, LUA_VERSION_NUM);
    return 1;
}

int luaopen_abiprobe(lua_State *state) {
    lua_newtable(state);
    lua_pushcfunction(state, version);
    lua_setfield(state, -2, "version");
    return 1;
}
EOF
tar -czf "${ROCKS}/abiprobe-0.1.0.tar.gz" -C "${ROCKS}" abiprobe-0.1.0
cat > "${ROCKS}/abiprobe-0.1.0-1.rockspec" <<EOF
package = "abiprobe"
version = "0.1.0-1"
source = { url = "http://localhost:${RANDOM_PORT}/abiprobe-0.1.0.tar.gz" }
dependencies = { "lua >= 5.1" }
build = { type = "builtin", modules = { abiprobe = "abiprobe.c" } }
EOF
for version in 5.1 5.2 5.3 5.4; do
    echo '{"repository":{"abiprobe":{"0.1.0-1":[{"arch":"rockspec"}]}}}' > "${ROCKS}/manifest-${version}.json"
done
cp "${ROCKS}/manifest-5.4.json" "${ROCKS}/manifest.json"

python3 -m http.server "${RANDOM_PORT}" --directory "${ROCKS}" >"${WORKDIR}/rocks-server.log" 2>&1 &
MOCK_PID=$!
export MOONSTONE_LUAROCKS_URL="http://localhost:${RANDOM_PORT}"
for _ in {1..60}; do
    curl -fsS "${MOONSTONE_LUAROCKS_URL}/manifest-5.4.json" >/dev/null 2>&1 && break
    sleep 0.5
done
curl -fsS "${MOONSTONE_LUAROCKS_URL}/manifest-5.4.json" >/dev/null

# ── example/abitool: a Lua-script tool on lua@5.4.7 that needs abiprobe ─────
"${MOON_BIN}" registry init --file "${REGISTRY}"
mkdir -p "${WORKDIR}/tool-pkg" "${WORKDIR}/tool-src/bin"
cat > "${WORKDIR}/tool-src/bin/abitool.lua" <<'LUA'
#!/usr/bin/env lua
print(_VERSION .. " abiprobe " .. require("abiprobe").version())
LUA
chmod +x "${WORKDIR}/tool-src/bin/abitool.lua"
tar -czf "${WORKDIR}/tool-pkg/blob.tar.gz" -C "${WORKDIR}/tool-src" .
cat > "${WORKDIR}/tool-pkg/package.toml" <<'EOF'
[package]
name = "example/abitool"
version = "1.0.0"
kind = "bin"

[[artifacts]]
id = "source"
kind = "source"
target = "any"
format = "tar.gz"
url = "placeholder.tar.gz"
hash = "b3:placeholder"
runtime = "lua@5.4.7"
lua_abi = "lua54"
lua_api = "lua-5.4"

[artifacts.materialize]
type = "archive"

[[artifacts.provides]]
kind = "bin_lua"
name = "abitool"
path = "bin/abitool.lua"

[[dependencies]]
name = "abiprobe"
constraint = ">=0.1.0"
resolver = "rocks"
role = "runtime"
EOF
"${MOON_BIN}" registry --file "${REGISTRY}" publish --descriptor "${WORKDIR}/tool-pkg/package.toml" --blob "${WORKDIR}/tool-pkg/blob.tar.gz"

# A real interpreter for the LuaJIT stub to delegate rockspec evaluation to.
HOST_LUA_PROJECT="${WORKDIR}/host-lua"
mkdir -p "${HOST_LUA_PROJECT}"
(cd "${HOST_LUA_PROJECT}" && "${MOON_BIN}" init . --name host-lua --no-git --no-sync)
(cd "${HOST_LUA_PROJECT}" && "${MOON_BIN}" set lua@5.4.7 >/dev/null)
HOST_LUA="${HOST_LUA_PROJECT}/.moonstone/env/bin/lua"
[[ -x "${HOST_LUA}" ]] || fail "could not locate the synthetic lua 5.4.7"
export MOONSTONE_SYNTHETIC_LUAJIT_DELEGATE="${HOST_LUA}"

APP="${WORKDIR}/app"
mkdir -p "${APP}"
(cd "${APP}" && "${MOON_BIN}" init . --name native-abi-app --no-git --no-sync)
(cd "${APP}" && "${MOON_BIN}" set luajit@2.1 --no-sync)
(cd "${APP}" && "${MOON_BIN}" registry add local "file://${REGISTRY}")
cat >> "${APP}/moonstone.toml" <<'EOF'

[scripts]
probe = "abitool"
EOF

echo "━━━ the tool's C module is realized for the tool's ABI ━━━"
(cd "${APP}" && "${MOON_BIN}" add "local:example/abitool@1.0.0" --tool --jobs 1)

LOCK="${APP}/moonstone.lock"
# One realization, for 5.4, tied to the tool's scope.
[[ "$(grep -c '^name = "abiprobe"$' "${LOCK}")" == 1 ]] || { cat "${LOCK}" >&2; fail "expected exactly one abiprobe realization"; }
grep -A30 '^name = "abiprobe"$' "${LOCK}" | sed '/^$/q' > "${WORKDIR}/probe-entry"
grep -q '^lua_abi = "5.4"$' "${WORKDIR}/probe-entry" || { cat "${WORKDIR}/probe-entry" >&2; fail "abiprobe was not realized for ABI 5.4"; }
grep -q '^scopes = \["example/abitool"\]$' "${WORKDIR}/probe-entry" || { cat "${WORKDIR}/probe-entry" >&2; fail "abiprobe is not tied to the tool's scope"; }

STORE_DIR="${MOONSTONE_DATA}/store/v0"
if find "${STORE_DIR}" -name manifest.toml -exec grep -l '^name = "abiprobe"$' {} \; | xargs grep -l '^lua_abi = "5.1"$' 2>/dev/null | grep -q .; then
    fail "abiprobe was also built for the project's ABI 5.1"
fi

expected="Lua 5.4 abiprobe 504"
LAUNCHER="${APP}/.moonstone/env/bin/abitool"
[[ -f "${LAUNCHER}" && ! -L "${LAUNCHER}" ]] || fail "expected a launcher at ${LAUNCHER}"
[[ "$(cd / && env -i HOME="${HOME}" PATH=/usr/bin:/bin "${LAUNCHER}")" == "${expected}" ]] || fail "launcher did not load the 5.4 module"
[[ "$(cd "${APP}" && "${MOON_BIN}" exec -- abitool)" == "${expected}" ]] || fail "moon exec did not load the 5.4 module"
[[ "$(cd "${APP}" && "${MOON_BIN}" run probe | grep -v -e '^> ' -e '^$')" == "${expected}" ]] || fail "moon run did not load the 5.4 module"

echo "━━━ the module stays out of the project's environment ━━━"
if find "${APP}/.moonstone/env/lib" "${APP}/.moonstone/env/share" -name 'abiprobe*' 2>/dev/null | grep -q .; then
    find "${APP}/.moonstone/env/lib" "${APP}/.moonstone/env/share" -name 'abiprobe*' >&2
    fail "the tool's 5.4 C module was projected into the project's environment"
fi
grep -q 'abiprobe' "${APP}/.moonstone/env/bin-runtime/abitool/env.toml" || fail "the tool's scope does not list abiprobe"
# Project code cannot load it (the stub runs scripts on the delegate).
echo 'assert(not pcall(require, "abiprobe"), "project code loaded the tool module")' > "${WORKDIR}/project_check.lua"
(cd "${APP}" && "${MOON_BIN}" exec -- luajit "${WORKDIR}/project_check.lua") || fail "project code can require the tool's private C module"

echo "━━━ --locked replays the scoped realization, also from source ━━━"
cp "${LOCK}" "${WORKDIR}/lock.before"
(cd "${APP}" && "${MOON_BIN}" sync --locked >/dev/null)
cmp -s "${LOCK}" "${WORKDIR}/lock.before" || fail "moon sync --locked rewrote the lock"
PROBE_ARTIFACT="$(dirname "$(find "${STORE_DIR}" -name manifest.toml -exec grep -l '^name = "abiprobe"$' {} \; | awk 'NR == 1')")"
rm -rf "${PROBE_ARTIFACT}" "${APP}/.moonstone/env"
(cd "${APP}" && "${MOON_BIN}" sync --locked >/dev/null)
cmp -s "${LOCK}" "${WORKDIR}/lock.before" || fail "replay after purge rewrote the lock"
[[ "$(cd "${APP}" && "${MOON_BIN}" exec -- abitool)" == "${expected}" ]] || fail "replayed module did not load"
(cd "${APP}" && "${MOON_BIN}" sync >/dev/null)
cmp -s "${LOCK}" "${WORKDIR}/lock.before" || fail "a plain sync of an up-to-date lock rewrote it"

echo "━━━ ✓ tool scope native ABI contract passed ━━━"
