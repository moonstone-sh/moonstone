#!/usr/bin/env bash
set -euo pipefail

# Contract: `[[build.lua_cmodule]]` with builder = "cargo".
# - `moon sync` builds a path dependency's declared module and the project's
#   own declared module for the host, and projects both into
#   .moonstone/env/lib/lua/<abi>/<name>.<ext> as links to Cargo's output;
# - `[provides] types` directories appear under .moonstone/env/share/types/
#   and never on LUA_PATH / LUA_CPATH;
# - `moon build --json` stages the module under <out>/<target>/lib/;
# - a failing build fails the sync with a diagnostic naming the module.
#
# The crates have no dependencies (offline): they declare the two Lua C API
# functions they use and take them from the host interpreter at load time.

case "$(uname -s)" in
    Linux|FreeBSD) ;;
    *) echo "SKIP: cargo Lua C module contract runs on ELF hosts (macOS needs -undefined dynamic_lookup, Windows lua54.dll import)"; exit 0 ;;
esac

PROJECT_ROOT="${PROJECT_ROOT:-$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)}"
# The synthetic harness replaces HOME; keep the real Rust toolchain reachable.
REAL_HOME="$(getent passwd "$(id -un)" 2>/dev/null | cut -d: -f6 || true)"
export RUSTUP_HOME="${RUSTUP_HOME:-${REAL_HOME}/.rustup}"
export CARGO_HOME="${CARGO_HOME:-${REAL_HOME}/.cargo}"
export PATH="${CARGO_HOME}/bin:${PATH}"
if [[ -z "${MOONSTONE_HOME:-}" ]]; then
    source "${PROJECT_ROOT}/tests/scripts/install_synthetic.sh"
fi
if ! cargo --version >/dev/null 2>&1; then
    echo "SKIP: cargo is not available"
    exit 0
fi
MOON_BIN="${PROJECT_ROOT}/zig-out/bin/moon"

WORKDIR="$(mktemp -d /tmp/moonstone-cargo-cmodule.XXXXXX)"
trap 'rm -rf "${WORKDIR}"' EXIT
export CARGO_TARGET_DIR="${WORKDIR}/cargo-target"

write_crate() { # dir lib value
    mkdir -p "$1/native"
    cat > "$1/Cargo.toml" <<TOML
[package]
name = "$2-crate"
version = "0.1.0"
edition = "2021"
publish = false

[lib]
name = "$2"
path = "native/lib.rs"
crate-type = ["cdylib"]

[workspace]
TOML
    cat > "$1/native/lib.rs" <<RS
use std::os::raw::{c_int, c_void};
unsafe extern "C" {
    fn lua_pushinteger(l: *mut c_void, n: i64);
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn luaopen_$2(l: *mut c_void) -> c_int {
    unsafe { lua_pushinteger(l, $3) };
    1
}
RS
}

DEP="${WORKDIR}/probe"
APP="${WORKDIR}/app"
mkdir -p "${DEP}/src" "${DEP}/types" "${APP}"
write_crate "${DEP}" cprobe 42
printf -- '---@meta cprobe\n---@type integer\nlocal cprobe\nreturn cprobe\n' > "${DEP}/types/cprobe.lua"
cat > "${DEP}/moonstone.toml" <<'TOML'
[package]
name = "cprobe"
version = "0.1.0"
kind = "lib"

[interpreter]
name = "lua"
version = "5.4"
abi = "5.4"

[provides]
types = "types"

[[build.lua_cmodule]]
name = "cprobe"
builder = "cargo"
TOML

(
    cd "${APP}"
    "${MOON_BIN}" init . --name cargo-app --kind script --interpreter lua@5.4 --no-git --no-sync
    write_crate "${APP}/rust" appmod 7
    cat >> moonstone.toml <<'TOML'

[[build.lua_cmodule]]
name = "appmod"
builder = "cargo"
manifest = "rust/Cargo.toml"
TOML
    "${MOON_BIN}" add path:../probe
)

cd "${APP}"
grep -q '^\[\[build.lua_cmodule\]\]' moonstone.toml || { echo "ERROR: moon add dropped [[build.lua_cmodule]]" >&2; cat moonstone.toml >&2; exit 1; }

for module in cprobe appmod; do
    if [[ ! -L ".moonstone/env/lib/lua/5.4/${module}.so" ]]; then
        echo "ERROR: ${module} was not projected" >&2
        find .moonstone/env -maxdepth 5 >&2
        exit 1
    fi
done
[[ ".moonstone/env/lib/lua/5.4/cprobe.so" -ef "${CARGO_TARGET_DIR}/release/libcprobe.so" ]]

out="$("${MOON_BIN}" exec -- lua -e 'print(require("cprobe") + require("appmod"))')"
[[ "${out}" == "49" ]] || { echo "ERROR: expected 49, got ${out}" >&2; exit 1; }

[[ -f ".moonstone/env/share/types/cprobe/types/cprobe.lua" ]] || { echo "ERROR: type stubs were not projected" >&2; exit 1; }
paths="$("${MOON_BIN}" exec -- lua -e 'print(package.path .. "|" .. package.cpath)')"
if [[ "${paths}" == *"share/types"* ]]; then
    echo "ERROR: type stubs are on the module search path: ${paths}" >&2
    exit 1
fi

json="$("${MOON_BIN}" build --json --out "${WORKDIR}/stage")"
echo "${json}" | grep -q '"contract":"moonstone:native-build:v1"'
echo "${json}" | grep -q '"path":"appmod.so"'
host_target="$(echo "${json}" | sed -n 's/.*"target":"\([^"]*\)".*/\1/p')"
[[ -f "${WORKDIR}/stage/${host_target}/lib/appmod.so" ]]

# A failing build must fail the sync and name the module.
echo 'this is not rust' >> "${DEP}/native/lib.rs"
if "${MOON_BIN}" sync > "${WORKDIR}/fail.log" 2>&1; then
    echo "ERROR: sync succeeded although cargo failed" >&2
    exit 1
fi
grep -q "cargo failed to build the Lua C module 'cprobe'" "${WORKDIR}/fail.log" || { cat "${WORKDIR}/fail.log" >&2; exit 1; }

echo "━━━ ✓ cargo Lua C module contract passed ━━━"
