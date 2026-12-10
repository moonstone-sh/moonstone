#!/usr/bin/env bash
set -euo pipefail

# Test: a "bin" package that publishes only a bin_lua provision keeps its
# library under libexec/<name>/src, beside its entry script (the shape of
# moonstone/valua and moonstone/clingy). A project depending on it gets the
# library projected into share/lua by convention -- but not the entry
# script: libexec/<name>/src/main.lua is no module, and projecting it put a
# top-level `main` into every consumer (modman's Quaver build rejected the
# duplicate against its own main.lua). A single-file tool whose entry is
# <name>.lua is still its library and stays projected.

PROJECT_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)"
if [[ -z "${MOONSTONE_HOME:-}" ]]; then
    source "${PROJECT_ROOT}/tests/scripts/install_synthetic.sh"
fi
MOON_BIN="${PROJECT_ROOT}/zig-out/bin/moon"

WORKDIR="$(mktemp -d /tmp/moonstone-bin-lua-entry-projection.XXXXXX)"
trap 'rm -rf "${WORKDIR}"' EXIT
REGISTRY="${WORKDIR}/registry"
PROJECT="${WORKDIR}/project"

"${MOON_BIN}" registry init --file "${REGISTRY}"

# publish_bin <name> <entry file> : a bin package with <name>.lua and, when
# the entry differs, the entry script beside it under libexec/<name>/src.
publish_bin() {
    local name="$1" entry="$2"
    local src="${WORKDIR}/${name}-src" pkg="${WORKDIR}/${name}-pkg"
    mkdir -p "${src}/bin" "${src}/libexec/${name}/src" "${pkg}"
    cat > "${src}/libexec/${name}/src/${name}.lua" <<LUA
return { name = "${name}" }
LUA
    if [[ "${entry}" != "${name}.lua" ]]; then
        cat > "${src}/libexec/${name}/src/${entry}" <<LUA
print(require("${name}").name)
LUA
    fi
    printf '#!/bin/sh\nexit 0\n' > "${src}/bin/${name}"
    chmod +x "${src}/bin/${name}"
    tar -czf "${pkg}/blob.tar.gz" -C "${src}" .
    cat > "${pkg}/package.toml" <<EOF
[package]
name = "example/${name}"
version = "1.0.0"
kind = "bin"

[[artifacts]]
id = "source"
kind = "source"
target = "any"
format = "tar.gz"
url = "placeholder.tar.gz"
hash = "b3:placeholder"

[artifacts.materialize]
type = "archive"

[[artifacts.provides]]
kind = "bin_lua"
name = "${name}"
path = "bin/${name}"
entry_point = "libexec/${name}/src/${entry}"
EOF
    "${MOON_BIN}" registry --file "${REGISTRY}" publish --descriptor "${pkg}/package.toml" --blob "${pkg}/blob.tar.gz"
}

publish_bin validator main.lua
publish_bin solo solo.lua

mkdir -p "${PROJECT}"
(cd "${PROJECT}" && "${MOON_BIN}" init . --name bin-lua-entry-app --no-git --no-sync)
(cd "${PROJECT}" && "${MOON_BIN}" set lua@5.4.7 --no-sync)
(cd "${PROJECT}" && "${MOON_BIN}" registry add local "file://${REGISTRY}")
(cd "${PROJECT}" && "${MOON_BIN}" add "local:example/validator@1.0.0" --jobs 1)
(cd "${PROJECT}" && "${MOON_BIN}" add "local:example/solo@1.0.0" --jobs 1)

SHARE="${PROJECT}/.moonstone/env/share/lua/5.4"
for module in validator.lua solo.lua; do
    if [[ ! -f "${SHARE}/${module}" ]]; then
        echo "Fail: expected ${module} projected into share/lua/5.4" >&2
        ls -la "${SHARE}" >&2 || true
        exit 1
    fi
done
if [[ -e "${SHARE}/main.lua" ]]; then
    echo "Fail: validator's bin_lua entry script was projected as module 'main'" >&2
    exit 1
fi

OUTPUT="$(cd "${PROJECT}" && "${MOON_BIN}" exec -- lua -e 'print(require("validator").name, require("solo").name, (pcall(require, "main")))')"
if [[ "${OUTPUT}" != $'validator\tsolo\tfalse' ]]; then
    echo "Fail: expected 'validator<TAB>solo<TAB>false', got: ${OUTPUT}" >&2
    exit 1
fi

echo "━━━ ✓ bin_lua entry projection test passed ━━━"
