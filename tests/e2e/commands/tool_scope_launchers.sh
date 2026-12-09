#!/usr/bin/env bash
set -euo pipefail

# Contract: a role="tool" binary works from any caller, not only `moon exec`.
#
# - Its libraries stay in its own scope: nothing of the tool's closure is
#   projected into the project's share/lua (hosts such as Neovim read that tree).
# - env/bin/<tool> applies the tool's scope itself, so a plain `moon run`
#   command, a shell script calling several tools, an editor, or a shell with
#   env/bin on PATH all run it with the right modules and interpreter, even
#   with no `moon` on PATH.
# - A tool locked to another interpreter than the project's keeps it (the
#   synthetic registry has lua 5.4.x and LuaJIT 2.1, so the other project is
#   on LuaJIT).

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
WORKDIR="$(mktemp -d /tmp/moonstone-tool-scope-launchers.XXXXXX)"
trap 'rm -rf "${WORKDIR}"' EXIT
REGISTRY="${WORKDIR}/registry"

fail() {
    echo "Fail: $*" >&2
    exit 1
}

"${MOON_BIN}" registry init --file "${REGISTRY}"

# example/scoped-lib: a library laid out as LuaRocks installs one
# (share/lua/<version>/...), the layout the root fallback projection walks.
mkdir -p "${WORKDIR}/lib-pkg" "${WORKDIR}/lib-src/share/lua/5.4/scoped_lib"
cat > "${WORKDIR}/lib-src/share/lua/5.4/scoped_lib/init.lua" <<'LUA'
return { greet = function() return "hello from scoped_lib on " .. _VERSION end }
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

# example/greeter: a Lua-script tool on lua@5.4.7 that requires scoped-lib.
mkdir -p "${WORKDIR}/tool-pkg" "${WORKDIR}/tool-src/bin"
cat > "${WORKDIR}/tool-src/bin/greeter.lua" <<'LUA'
#!/usr/bin/env lua
print(require("scoped_lib").greet())
LUA
chmod +x "${WORKDIR}/tool-src/bin/greeter.lua"
tar -czf "${WORKDIR}/tool-pkg/blob.tar.gz" -C "${WORKDIR}/tool-src" .
cat > "${WORKDIR}/tool-pkg/package.toml" <<'EOF'
[package]
name = "example/greeter"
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
name = "greeter"
path = "bin/greeter.lua"

[[dependencies]]
name = "example/scoped-lib"
constraint = "^1.0.0"
role = "runtime"
EOF
"${MOON_BIN}" registry --file "${REGISTRY}" publish --descriptor "${WORKDIR}/tool-pkg/package.toml" --blob "${WORKDIR}/tool-pkg/blob.tar.gz"

new_project() {
    local dir="$1" interpreter="$2"
    mkdir -p "${dir}"
    (cd "${dir}" && "${MOON_BIN}" init . --name "$(basename "${dir}")" --no-git --no-sync)
    (cd "${dir}" && "${MOON_BIN}" set "${interpreter}" --no-sync)
    (cd "${dir}" && "${MOON_BIN}" registry add local "file://${REGISTRY}")
    (cd "${dir}" && "${MOON_BIN}" add "local:example/greeter@1.0.0" --tool --jobs 1)
    cat >> "${dir}/moonstone.toml" <<'EOF'

[scripts]
greet = "greeter"
twice = { shell = "greeter && greeter" }
EOF
}

expect_greeting() {
    local label="$1" output="$2" version="$3"
    [[ "${output}" == "hello from scoped_lib on Lua ${version}" ]] || fail "${label}: got '${output}'"
}

# `moon run` prints a "> <script>" header before the script's own output.
run_output() {
    (cd "$1" && "${MOON_BIN}" run "$2") | grep -v -e '^> ' -e '^$'
}

clean_env() {
    # No moon, no inherited Lua paths.
    env -i HOME="${HOME}" PATH="/usr/bin:/bin" "$@"
}

echo "━━━ same interpreter as the tool ━━━"
SAME="${WORKDIR}/same"
new_project "${SAME}" lua@5.4.7

echo "━━━ the tool's library stays out of the project's share/lua ━━━"
if find "${SAME}/.moonstone/env/share/lua" -path '*scoped_lib*' | grep -q .; then
    find "${SAME}/.moonstone/env/share/lua" -path '*scoped_lib*' >&2
    fail "scoped_lib (a tool dependency) was projected into the project's share/lua"
fi
(cd "${SAME}" && "${MOON_BIN}" exec -- lua -e 'assert(not pcall(require, "scoped_lib"))') \
    || fail "project code can require the tool's private library"
# The language server still sees it, through the tree only .luarc.json lists.
find "${SAME}/.moonstone/env/share/lua-tools/5.4" -path '*scoped_lib*' | grep -q . \
    || fail "scoped_lib missing from share/lua-tools for LSP completions"

echo "━━━ env/bin/greeter runs without moon ━━━"
LAUNCHER="${SAME}/.moonstone/env/bin/greeter"
[[ -f "${LAUNCHER}" && ! -L "${LAUNCHER}" && -x "${LAUNCHER}" ]] || fail "expected ${LAUNCHER} to be an executable launcher"
expect_greeting "direct" "$(clean_env "${LAUNCHER}")" 5.4
expect_greeting "PATH lookup from /" "$(cd / && clean_env sh -c "PATH='${SAME}/.moonstone/env/bin':\$PATH greeter")" 5.4
# An editor is just another caller: Neovim runs the tool by path and by PATH.
if NVIM_BIN="$(command -v nvim)"; then
    expect_greeting "Neovim, by path" "$(cd / && clean_env "${NVIM_BIN}" --clean --headless \
        +"lua io.stdout:write((vim.fn.system({'${LAUNCHER}'}):gsub('\n\$', '')))" +qa)" 5.4
    expect_greeting "Neovim, PATH lookup" "$(cd / && clean_env "${NVIM_BIN}" --clean --headless \
        +"lua vim.env.PATH = '${SAME}/.moonstone/env/bin:' .. vim.env.PATH; io.stdout:write((vim.fn.system({'greeter'}):gsub('\n\$', '')))" +qa)" 5.4
else
    echo "SKIP: nvim not installed, Neovim caller not checked"
fi

echo "━━━ every moon entry point agrees ━━━"
expect_greeting "moon exec" "$(cd "${SAME}" && "${MOON_BIN}" exec -- greeter)" 5.4
expect_greeting "moon run (plain)" "$(run_output "${SAME}" greet)" 5.4
[[ "$(run_output "${SAME}" twice | sort -u)" == "hello from scoped_lib on Lua 5.4" ]] \
    || fail "moon run (shell, two calls) did not reach the tool's scope"

echo "━━━ moon run applies the scope itself (as on Windows, without launchers) ━━━"
TARGET="$(sed -n "s/^exec '\(.*\)' \"\$@\"\$/\1/p" "${LAUNCHER}")"
[[ -x "${TARGET}" ]] || fail "could not read the launcher's target"
rm "${LAUNCHER}"
ln -s "${TARGET}" "${LAUNCHER}"
expect_greeting "moon run, plain link" "$(run_output "${SAME}" greet)" 5.4
expect_greeting "moon exec, plain link" "$(cd "${SAME}" && "${MOON_BIN}" exec -- greeter)" 5.4
(cd "${SAME}" && "${MOON_BIN}" sync >/dev/null)
[[ -f "${LAUNCHER}" && ! -L "${LAUNCHER}" ]] || fail "moon sync did not restore the launcher"

echo "━━━ project on LuaJIT: the tool keeps lua@5.4.7 ━━━"
OTHER="${WORKDIR}/other"
new_project "${OTHER}" luajit@2.1
expect_greeting "isolated, direct" "$(clean_env "${OTHER}/.moonstone/env/bin/greeter")" 5.4
expect_greeting "isolated, moon run" "$(run_output "${OTHER}" greet)" 5.4
# The synthetic LuaJIT only answers the runtime probe, so check the
# projection: the project's lua is still LuaJIT's (and the greeter above could
# only print "Lua 5.4" on its own interpreter).
[[ "$(readlink "${OTHER}/.moonstone/env/bin/lua")" == *luajit-2.1* ]] || fail "the project interpreter changed"

echo "━━━ path-linked tool: same contract through its live-link shim ━━━"
LINKED_TOOL="${WORKDIR}/linked-tool"
LINKED_APP="${WORKDIR}/linked-app"
mkdir -p "${LINKED_TOOL}/src" "${LINKED_APP}"
cat > "${LINKED_TOOL}/moonstone.toml" <<'TOML'
manifest_version = 2

[package]
name = "linked-tool"
version = "0.1.0"
kind = "script"

[interpreter]
name = "lua"
version = "5.4.7"
abi = "5.4"
TOML
echo 'print("hello from linked tool on " .. _VERSION)' > "${LINKED_TOOL}/src/main.lua"
(cd "${LINKED_TOOL}" && "${MOON_BIN}" link >/dev/null)
cat > "${LINKED_APP}/moonstone.toml" <<'TOML'
manifest_version = 2

[package]
name = "linked-app"
version = "0.1.0"
kind = "script"

[interpreter]
name = "luajit"
version = "2.1.1783773675"
abi = "5.1"

[[dependencies]]
name = "linked-tool"
constraint = "link:linked-tool"
role = "tool"

[scripts]
hello = "linked-tool"
TOML
(cd "${LINKED_APP}" && "${MOON_BIN}" sync >/dev/null)
if find "${LINKED_APP}/.moonstone/env/share/lua" -name 'main.lua' | grep -q .; then
    fail "the linked tool's src/ was projected into the project's share/lua"
fi
expected="hello from linked tool on Lua 5.4"
[[ "$(cd "${LINKED_APP}" && "${MOON_BIN}" exec -- linked-tool)" == "${expected}" ]] || fail "linked tool via moon exec"
[[ "$(run_output "${LINKED_APP}" hello)" == "${expected}" ]] || fail "linked tool via moon run"
[[ "$(cd / && clean_env "${LINKED_APP}/.moonstone/env/bin/linked-tool")" == "${expected}" ]] \
    || fail "linked tool run directly did not use its own lua@5.4.7"

echo "━━━ path-linked bin tool: its bin/ script runs on its interpreter with its src/ ━━━"
LINKED_BIN="${WORKDIR}/linked-bin"
mkdir -p "${LINKED_BIN}/src" "${LINKED_BIN}/bin"
cat > "${LINKED_BIN}/moonstone.toml" <<'TOML'
manifest_version = 2

[package]
name = "linked-bin"
version = "0.1.0"
kind = "bin"

[interpreter]
name = "lua"
version = "5.4.7"
abi = "5.4"
TOML
echo 'return { hello = function() return "hello from linked bin on " .. _VERSION end }' > "${LINKED_BIN}/src/linked_bin_core.lua"
printf '#!/usr/bin/env lua\nprint(require("linked_bin_core").hello())\n' > "${LINKED_BIN}/bin/linked-bin"
chmod +x "${LINKED_BIN}/bin/linked-bin"
(cd "${LINKED_BIN}" && "${MOON_BIN}" link >/dev/null)
cat >> "${LINKED_APP}/moonstone.toml" <<'TOML'

[[dependencies]]
name = "linked-bin"
constraint = "link:linked-bin"
role = "tool"
TOML
(cd "${LINKED_APP}" && "${MOON_BIN}" sync >/dev/null)
if find "${LINKED_APP}/.moonstone/env/share/lua" -name 'linked_bin_core.lua' | grep -q .; then
    fail "the linked bin tool's src/ was projected into the project's share/lua"
fi
expected="hello from linked bin on Lua 5.4"
[[ "$(cd "${LINKED_APP}" && "${MOON_BIN}" exec -- linked-bin)" == "${expected}" ]] || fail "linked bin via moon exec"
[[ "$(cd / && clean_env "${LINKED_APP}/.moonstone/env/bin/linked-bin")" == "${expected}" ]] \
    || fail "linked bin run directly did not use its own lua@5.4.7 and src/"

echo "━━━ ✓ tool scope launchers contract passed ━━━"
