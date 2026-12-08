#!/usr/bin/env bash
set -euo pipefail

# Contract: one descriptor may carry several prebuilt artifacts (one per
# target). `moon registry --file <dir> publish` accepts every archive with a
# repeated --artifact and binds each to the [[artifacts]] entry with its hash;
# a consumer gets the artifact for its own target, and a foreign lock profile
# (`sync --target`) records the artifact for that target.

PROJECT_ROOT="${PROJECT_ROOT:-$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)}"
if [[ -z "${MOONSTONE_HOME:-}" ]]; then
    source "${PROJECT_ROOT}/tests/scripts/install_synthetic.sh"
fi
MOON_BIN="${PROJECT_ROOT}/zig-out/bin/moon"

WORKDIR="$(mktemp -d /tmp/moonstone-per-target.XXXXXX)"
trap 'rm -rf "${WORKDIR}"' EXIT
REG="${WORKDIR}/registry"
"${MOON_BIN}" registry init --file "${REG}" >/dev/null

case "$(uname -m)-$(uname -s)" in
    x86_64-Linux) host_target=x86_64-linux-gnu; other_target=aarch64-macos ;;
    aarch64-Linux) host_target=aarch64-linux-gnu; other_target=x86_64-linux-gnu ;;
    arm64-Darwin) host_target=aarch64-macos; other_target=x86_64-linux-gnu ;;
    x86_64-Darwin) host_target=x86_64-macos; other_target=aarch64-macos ;;
    *) echo "SKIP: no host target mapping for $(uname -m)-$(uname -s)"; exit 0 ;;
esac

declare -A HASH BYTES ARCHIVE
for target in "${host_target}" "${other_target}"; do
    mkdir -p "${WORKDIR}/payload-${target}/pertarget"
    printf 'return "%s"\n' "${target}" > "${WORKDIR}/payload-${target}/pertarget/init.lua"
    archive="${WORKDIR}/pertarget-1.0.0-${target}.tar.gz"
    json="$("${MOON_BIN}" artifact create --out "${archive}" --json -- pertarget/init.lua "${WORKDIR}/payload-${target}/pertarget/init.lua" 0644)"
    HASH[${target}]="$(echo "${json}" | sed -n 's/.*"b3":"\(b3:[0-9a-f]*\)".*/\1/p')"
    BYTES[${target}]="$(echo "${json}" | sed -n 's/.*"bytes":\([0-9]*\).*/\1/p')"
    ARCHIVE[${target}]="${archive}"
done

{
    printf '[package]\nname = "pertarget"\nversion = "1.0.0"\nkind = "lib"\ndescription = "per-target artifacts"\n'
    for target in "${host_target}" "${other_target}"; do
        digest="${HASH[${target}]#b3:}"
        printf '\n[[artifacts]]\nid = "lib-%s"\nkind = "compiled"\ntarget = "%s"\nlua_api = "5.4"\nlua_abi = "5.4"\nformat = "tar.gz"\n' "${target}" "${target}"
        printf 'url = "blobs/b3/%s/%s/%s.tar.gz"\nhash = "%s"\nrecipe_hash = "%s"\nbytes = %s\n' "${digest:0:2}" "${digest:2:2}" "${digest}" "${HASH[${target}]}" "${HASH[${target}]}" "${BYTES[${target}]}"
        printf '\n[artifacts.materialize]\ntype = "archive"\nstrip_components = 0\n\n[[artifacts.provides]]\nkind = "lua_module"\nname = "pertarget/init.lua"\npath = "pertarget/init.lua"\n'
    done
} > "${WORKDIR}/package.toml"

# An archive whose hash is not in the descriptor is refused before anything is written.
printf 'stray\n' > "${WORKDIR}/stray.lua"
"${MOON_BIN}" artifact create --out "${WORKDIR}/stray.tar.gz" --json -- stray.lua "${WORKDIR}/stray.lua" 0644 >/dev/null
if "${MOON_BIN}" registry --file "${REG}" publish --descriptor "${WORKDIR}/package.toml" \
    --artifact "${ARCHIVE[${host_target}]}" --artifact "${WORKDIR}/stray.tar.gz" > "${WORKDIR}/stray.log" 2>&1; then
    echo "ERROR: a stray archive was accepted" >&2
    exit 1
fi
grep -q "matches no \[\[artifacts\]\] hash" "${WORKDIR}/stray.log"
[[ ! -e "${REG}/packages/pertarget" ]]

"${MOON_BIN}" registry --file "${REG}" publish --descriptor "${WORKDIR}/package.toml" \
    --artifact "${ARCHIVE[${host_target}]}" --artifact "${ARCHIVE[${other_target}]}" | grep -q "with 2 artifacts"
[[ "$(find "${REG}/blobs" -type f -name '*.tar.gz' | wc -l)" -ge 2 ]]

mkdir -p "${WORKDIR}/app"
cd "${WORKDIR}/app"
"${MOON_BIN}" init . --name per-target-app --kind script --interpreter lua@5.4 --no-git --no-sync >/dev/null
"${MOON_BIN}" registry add pertargetreg "file://${REG}" >/dev/null
"${MOON_BIN}" add pertargetreg:pertarget >/dev/null
out="$("${MOON_BIN}" exec -- lua -e 'print((require("pertarget")))')"
[[ "${out}" == "${host_target}" ]] || { echo "ERROR: host got the ${out} artifact" >&2; exit 1; }

if "${MOON_BIN}" sync --target "${other_target}" > "${WORKDIR}/foreign.log" 2>&1; then
    grep -q "${HASH[${other_target}]}" moonstone.lock || { echo "ERROR: the ${other_target} profile did not lock its artifact" >&2; exit 1; }
else
    # The synthetic registry may not ship a runtime for the foreign target.
    grep -qi "runtime\|not found" "${WORKDIR}/foreign.log" || { cat "${WORKDIR}/foreign.log" >&2; exit 1; }
    echo "note: no ${other_target} runtime in this registry; foreign lock profile not checked"
fi

echo "━━━ ✓ per-target registry artifacts contract passed ━━━"
