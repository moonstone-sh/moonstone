#!/usr/bin/env bash
set -euo pipefail

# Test: a lockfile replays when the Lua runtime comes from a mirror of the
# registry that served it when the lock was written.
#
# A package built from source by a command materializer has a recipe hash
# that includes the identity of the runtime it was built with: the hash of
# the runtime's store manifest. Moonstone 0.11.4 recorded the serving
# registry's URL in every store manifest, so that identity, and the recipe
# hash, depended on where the runtime was downloaded from. Every lockfile
# with such a package went out of sync on a fresh store (CI), and would
# never replay from a mirror. The registry URL is provenance, not identity.

PROJECT_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)"
if [[ -z "${MOONSTONE_HOME:-}" ]]; then
    source "${PROJECT_ROOT}/tests/scripts/install_synthetic.sh"
fi
MOON_BIN="${PROJECT_ROOT}/zig-out/bin/moon"

WORKDIR="$(mktemp -d /tmp/moonstone-lock-replay-mirror.XXXXXX)"
trap 'rm -rf "${WORKDIR}"' EXIT
REGISTRY="${WORKDIR}/registry"
PROJECT="${WORKDIR}/project"

"${MOON_BIN}" registry init --file "${REGISTRY}"
mkdir -p "${WORKDIR}/src" "${WORKDIR}/pkg"
printf 'return "built"\n' > "${WORKDIR}/src/built.lua"
tar -czf "${WORKDIR}/pkg/blob.tar.gz" -C "${WORKDIR}/src" .
cat > "${WORKDIR}/pkg/package.toml" <<'EOF'
[package]
name = "example/command-built"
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
type = "command"
command = "true"
EOF
"${MOON_BIN}" registry --file "${REGISTRY}" publish --descriptor "${WORKDIR}/pkg/package.toml" --blob "${WORKDIR}/pkg/blob.tar.gz"

mkdir -p "${PROJECT}"
(cd "${PROJECT}" && "${MOON_BIN}" init . --name lock-mirror-app --no-git --no-sync)
(cd "${PROJECT}" && "${MOON_BIN}" set lua@5.4.7 --no-sync)
(cd "${PROJECT}" && "${MOON_BIN}" registry add local "file://${REGISTRY}")
(cd "${PROJECT}" && "${MOON_BIN}" add "local:example/command-built@1.0.0" --jobs 1)
grep -q 'name = "example/command-built"' "${PROJECT}/moonstone.lock"
LOCK_BEFORE="$(cat "${PROJECT}/moonstone.lock")"

# Replay on a fresh store whose runtime registry is a mirror: the same
# registry content at another URL.
MIRROR="${WORKDIR}/runtime-mirror"
cp -r "${MOONSTONE_REGISTRY_PATH#file://}" "${MIRROR}"
FRESH="${WORKDIR}/fresh"
mkdir -p "${FRESH}/config" "${FRESH}/data" "${FRESH}/cache"
cat > "${FRESH}/config/config.toml" <<EOF
[moonstone]
default_runtime = "lua-5.4.7"

[paths]
store = "${FRESH}/data/store/v0"
index = "${FRESH}/data/index/v0"
cache = "${FRESH}/cache"
downloads = "${FRESH}/cache/downloads"
shims = "${FRESH}/data/v0/shims"
EOF
if ! (cd "${PROJECT}" && rm -rf .moonstone/env && \
    MOONSTONE_CONFIG="${FRESH}/config" MOONSTONE_DATA="${FRESH}/data" MOONSTONE_CACHE="${FRESH}/cache" \
    MOONSTONE_REGISTRY_PATH="${MIRROR}" "${MOON_BIN}" sync --locked); then
    echo "Fail: the lock did not replay with the runtime from a registry mirror" >&2
    exit 1
fi
if [[ "$(cat "${PROJECT}/moonstone.lock")" != "${LOCK_BEFORE}" ]]; then
    echo "Fail: a locked replay changed moonstone.lock" >&2
    exit 1
fi
RUNTIME_MANIFEST=$(find "${FRESH}/data/store" -path '*lua-5.4.7/manifest.toml' | head -1)
if ! grep -Fq "registry = \"${MIRROR}\"" "${RUNTIME_MANIFEST}" && ! grep -Fq "registry = \"file://${MIRROR}\"" "${RUNTIME_MANIFEST}"; then
    echo "Note: the runtime manifest does not name the mirror; check that the replay fetched it" >&2
    grep -n 'registry' "${RUNTIME_MANIFEST}" >&2 || true
    exit 1
fi

echo "━━━ ✓ lock replay from a registry mirror passed ━━━"
