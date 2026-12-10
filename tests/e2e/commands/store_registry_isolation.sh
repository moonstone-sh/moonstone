#!/usr/bin/env bash
set -euo pipefail

# Test: a package version stored from one Moonstone registry must not
# satisfy a dependency that names another registry.
#
# Resolution looks in the local store first. Before Moonstone 0.11.4 the
# store index did not record which registry an artifact came from, so a
# version published only to a local test registry (`moon registry --file
# ... publish`, then added in some scratch project) was picked by every
# other project on the machine whose constraint it matched, even though
# their own registry never had it.

PROJECT_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)"
if [[ -z "${MOONSTONE_HOME:-}" ]]; then
    source "${PROJECT_ROOT}/tests/scripts/install_synthetic.sh"
fi
MOON_BIN="${PROJECT_ROOT}/zig-out/bin/moon"

WORKDIR="$(mktemp -d /tmp/moonstone-store-registry-isolation.XXXXXX)"
trap 'rm -rf "${WORKDIR}"' EXIT
SHARED="${WORKDIR}/shared-registry"
SCRATCH="${WORKDIR}/scratch-registry"

"${MOON_BIN}" registry init --file "${SHARED}"
"${MOON_BIN}" registry init --file "${SCRATCH}"

# publish <registry> <version>: example/isolated-lib at <version>.
publish() {
    local registry="$1" version="$2"
    local src="${WORKDIR}/src-${version}" pkg="${WORKDIR}/pkg-${version}"
    mkdir -p "${src}/isolated_lib" "${pkg}"
    printf 'return { version = "%s" }\n' "${version}" > "${src}/isolated_lib/init.lua"
    tar -czf "${pkg}/blob.tar.gz" -C "${src}" .
    cat > "${pkg}/package.toml" <<EOF
[package]
name = "example/isolated-lib"
version = "${version}"
kind = "lib"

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
kind = "lua_module"
name = "isolated_lib"
path = "isolated_lib/init.lua"
EOF
    "${MOON_BIN}" registry --file "${registry}" publish --descriptor "${pkg}/package.toml" --blob "${pkg}/blob.tar.gz"
}

publish "${SHARED}" 1.0.0
publish "${SCRATCH}" 1.1.0

new_project() {
    local dir="$1" name="$2" registry_name="$3" registry_path="$4"
    mkdir -p "${dir}"
    (cd "${dir}" && "${MOON_BIN}" init . --name "${name}" --no-git --no-sync)
    (cd "${dir}" && "${MOON_BIN}" set lua@5.4.7 --no-sync)
    (cd "${dir}" && "${MOON_BIN}" registry add "${registry_name}" "file://${registry_path}")
}

# A scratch project stores 1.1.0 from the scratch registry.
new_project "${WORKDIR}/scratch" scratch-app scratch "${SCRATCH}"
(cd "${WORKDIR}/scratch" && "${MOON_BIN}" add "scratch:example/isolated-lib@1.1.0" --jobs 1)
grep -q 'version = "1.1.0"' "${WORKDIR}/scratch/moonstone.lock"
STORED_MANIFEST=$(grep -l '^version = "1.1.0"$' $(find "${MOONSTONE_DATA}/store" -path '*isolated-lib-1.1.0/manifest.toml') | head -1)
if ! grep -Fq "registry = \"file://${SCRATCH}\"" "${STORED_MANIFEST}"; then
    echo "Fail: expected the stored manifest to record its registry" >&2
    cat "${STORED_MANIFEST}" >&2
    exit 1
fi

# A project asks for ^1.0.0 from the shared registry: the stored 1.1.0 came
# from the scratch registry, so it must get 1.0.0.
new_project "${WORKDIR}/app" isolated-app shared "${SHARED}"
(cd "${WORKDIR}/app" && "${MOON_BIN}" add "shared:example/isolated-lib@^1.0.0" --jobs 1)
# Re-resolve from moonstone.toml alone, which looks in the store first.
(cd "${WORKDIR}/app" && rm -f moonstone.lock && rm -rf .moonstone/env && "${MOON_BIN}" sync >/dev/null)
LOCKED=$(awk '/^name = "example\/isolated-lib"$/{f=1} f&&/^version = /{print; exit}' "${WORKDIR}/app/moonstone.lock")
if [[ "${LOCKED}" != 'version = "1.0.0"' ]]; then
    echo "Fail: expected example/isolated-lib 1.0.0 from the shared registry, got: ${LOCKED}" >&2
    exit 1
fi
OUTPUT="$(cd "${WORKDIR}/app" && "${MOON_BIN}" exec -- lua -e 'print(require("isolated_lib").version)')"
if [[ "${OUTPUT}" != "1.0.0" ]]; then
    echo "Fail: expected isolated_lib 1.0.0 at runtime, got: ${OUTPUT}" >&2
    exit 1
fi

# The scratch project still reuses its stored artifact.
(cd "${WORKDIR}/scratch" && rm -rf .moonstone/env && "${MOON_BIN}" sync --locked >/dev/null)
OUTPUT="$(cd "${WORKDIR}/scratch" && "${MOON_BIN}" exec -- lua -e 'print(require("isolated_lib").version)')"
if [[ "${OUTPUT}" != "1.1.0" ]]; then
    echo "Fail: expected the scratch project to keep isolated_lib 1.1.0, got: ${OUTPUT}" >&2
    exit 1
fi

echo "━━━ ✓ store registry isolation test passed ━━━"
