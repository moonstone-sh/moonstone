#!/usr/bin/env bash
set -euo pipefail

PROJECT_ROOT="${PROJECT_ROOT:-$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)}"
if [[ -z "${MOONSTONE_HOME:-}" ]]; then
    source "${PROJECT_ROOT}/tests/scripts/install_synthetic.sh"
fi

WORKDIR="$(mktemp -d /tmp/moonstone-manage-orbits.XXXXXX)"
trap 'rm -rf "${WORKDIR}"' EXIT

mkdir -p "${WORKDIR}/nested/child"

cat > "${WORKDIR}/moonstone.toml" <<'TOML'
[package]
name = "orbit-root"
version = "0.1.0"
kind = "script"

[interpreter]
name = "lua"
version = "5.4.7"
abi = "5.4"

[build.env]
OPENSSL_DIR = "/tmp/moonstone-openssl"
CC = { from = "CC", optional = true, default = "zig cc" }
TOML

cat > "${WORKDIR}/nested/child/moonstone.toml" <<'TOML'
[package]
name = "orbit-child"
version = "0.1.0"
kind = "script"

[interpreter]
name = "lua"
version = "5.4.7"
abi = "5.4"
TOML

cd "${WORKDIR}"
cat >> moonstone.toml <<'TOML'

[[orbits.member]]
name = "child"
path = "nested/child"
TOML
cp moonstone.toml before.toml
if moon sync --json >error.jsonl; then exit 1; fi
grep -q 'error.LegacyOrbitManifest' error.jsonl
grep -q 'path:' error.jsonl
if moon registry add moonstone "$MOONSTONE_REGISTRY_PATH" >result 2>&1; then exit 1; fi
cmp before.toml moonstone.toml
test ! -f moonstone.lock
moon -C nested/child registry add moonstone "$MOONSTONE_REGISTRY_PATH" >/dev/null
moon -C nested/child sync --json > "${WORKDIR}/orbit-sync.ndjson"
grep -Eq '^\{"contract":"moonstone:cli-events:v1"' "${WORKDIR}/orbit-sync.ndjson"
grep -Fq '"meta":{"command":"sync"' "${WORKDIR}/orbit-sync.ndjson"
grep -Fq '"value":"sync.complete"' "${WORKDIR}/orbit-sync.ndjson"
moon -C nested/child sync --quiet > "${WORKDIR}/orbit-sync-quiet.stdout" 2> "${WORKDIR}/orbit-sync-quiet.stderr"
test ! -s "${WORKDIR}/orbit-sync-quiet.stdout"
test ! -s "${WORKDIR}/orbit-sync-quiet.stderr"
moon -C nested/child sync --progress plain > "${WORKDIR}/orbit-sync-plain.stdout" 2> "${WORKDIR}/orbit-sync-plain.stderr"
grep -Fq 'Reading registry configuration'  "${WORKDIR}/orbit-sync-plain.stderr"
grep -Fq 'Project environment synchronized'  "${WORKDIR}/orbit-sync-plain.stderr"
if grep -q $'\033' "${WORKDIR}/orbit-sync-plain.stderr"; then
    echo "ERROR: plain sync emitted sync terminal control sequences"
    exit 1
fi
if moon -C nested/child sync --all >result 2>&1; then exit 1; fi
grep -q 'unknown flag --all' result
echo "Legacy manifest rejected and independent child usable"
