#!/usr/bin/env bash
set -euo pipefail

# Test: a path-linked tool finds its own runtime dependencies without a synced
# environment in its checkout.
#
# Since 0.11.0 a tool's dependencies are scoped to the tool (libexec/), not
# projected into the project's share/lua. A store tool gets them from its
# scope launcher; a path tool's launcher searched only its checkout's own
# .moonstone/env, so a tool checked out for CI (and never synced there)
# failed with "module not found" for a dependency the project had resolved
# and installed for it (Alter's CI with a Ballad checkout: `clingy`).

PROJECT_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)"
if [[ -z "${MOONSTONE_HOME:-}" ]]; then
    source "${PROJECT_ROOT}/tests/scripts/install_synthetic.sh"
fi
MOON_BIN="${PROJECT_ROOT}/zig-out/bin/moon"

WORKDIR="$(mktemp -d /tmp/moonstone-path-tool-deps.XXXXXX)"
trap 'rm -rf "${WORKDIR}"' EXIT
REGISTRY="${WORKDIR}/registry"

fail() {
    echo "Fail: $*" >&2
    exit 1
}

"${MOON_BIN}" registry init --file "${REGISTRY}"

mkdir -p "${WORKDIR}/lib-pkg" "${WORKDIR}/lib-src/share/lua/5.4/scoped_lib"
cat > "${WORKDIR}/lib-src/share/lua/5.4/scoped_lib/init.lua" <<'LUA'
return { greet = function() return "hello from scoped_lib" end }
LUA
tar -czf "${WORKDIR}/lib-pkg/blob.tar.gz" -C "${WORKDIR}/lib-src" .
cat > "${WORKDIR}/lib-pkg/package.toml" <<'EOF'
[package]
name = "example/scoped-lib"
version = "1.0.0"
kind = "lib"

[[artifacts]]
id = "source"
kind = "source"
target = "source"
format = "tar.gz"
url = "placeholder.tar.gz"
hash = "b3:placeholder"

[artifacts.materialize]
type = "archive"

[[artifacts.provides]]
kind = "lua_module"
name = "scoped_lib"
path = "share/lua/5.4/scoped_lib/init.lua"
EOF
"${MOON_BIN}" registry --file "${REGISTRY}" publish --descriptor "${WORKDIR}/lib-pkg/package.toml" --blob "${WORKDIR}/lib-pkg/blob.tar.gz"

# The tool: a source checkout with src/main.lua, never synced itself.
TOOL="${WORKDIR}/greeter"
mkdir -p "${TOOL}/src"
cat > "${TOOL}/moonstone.toml" <<'EOF'
manifest_version = 2

[package]
name = "example/greeter"
version = "0.1.0"
kind = "script"

[interpreter]
name = "lua"
version = "5.4.7"
abi = "5.4"

[[dependencies]]
name = "example/scoped-lib"
constraint = "^1.0.0"
role = "runtime"
EOF
cat > "${TOOL}/src/main.lua" <<'LUA'
print(require("scoped_lib").greet())
LUA

APP="${WORKDIR}/app"
mkdir -p "${APP}"
(cd "${APP}" && "${MOON_BIN}" init . --name path-tool-app --no-git --no-sync)
(cd "${APP}" && "${MOON_BIN}" set lua@5.4.7 --no-sync)
(cd "${APP}" && "${MOON_BIN}" registry add local "file://${REGISTRY}")
(cd "${APP}" && "${MOON_BIN}" add "path:${TOOL}" --tool --no-sync)
(cd "${APP}" && "${MOON_BIN}" sync --jobs 1)

[[ ! -e "${TOOL}/.moonstone" ]] || fail "the tool checkout must stay unsynced for this test"
[[ -z "$(find "${APP}/.moonstone/env/share/lua" -name 'scoped_lib*' 2>/dev/null)" ]] \
    || fail "a tool dependency was projected into the project's share/lua"

check() {
    local how="$1" output="$2"
    [[ "$(printf "%s\n" "${output}" | tail -n 1)" == "hello from scoped_lib" ]] || fail "${how}: unexpected output: ${output}"
}
echo 'assert(os.execute("moon exec -- greeter"))' > "${APP}/greet.lua"
check "moon run" "$(cd "${APP}" && PATH="${MOON_BIN%/*}:$PATH" "${MOON_BIN}" run greet.lua 2>&1)"
check "moon exec" "$(cd "${APP}" && "${MOON_BIN}" exec -- greeter 2>&1)"
check "plain launcher" "$(cd "${WORKDIR}" && env -u LUA_PATH -u LUA_CPATH "${APP}/.moonstone/env/bin/greeter" 2>&1)"

echo "━━━ ✓ path tool dependency modules test passed ━━━"
