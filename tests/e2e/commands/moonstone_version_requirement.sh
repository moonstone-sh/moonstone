#!/usr/bin/env bash
# A project that needs a newer Moonstone ([package].moonstone), and a lockfile
# written by a newer Moonstone (generated_by), fail with an explanation that
# names both versions instead of an unrelated parse or hash error.
set -euo pipefail

source "${PROJECT_ROOT}/tests/scripts/lib/assert.sh"

WORKDIR="/tmp/moonstone-contract-moonstone-version"
rm -rf "${WORKDIR}"
mkdir -p "${WORKDIR}/project/subdir"
cd "${WORKDIR}/project"

RUNNING="$(moon version --json | python3 -c 'import json, sys; print(json.loads(sys.stdin.readline())["data"]["version"])')"

moon init . --name version-contract --no-git
moon set lua@5.4 --no-sync

set_requirement() {
    python3 - "$1" <<'PY'
import re, sys
path = "moonstone.toml"
text = open(path).read()
text = re.sub(r'(?m)^moonstone = .*\n', '', text)
if sys.argv[1]:
    text = re.sub(r'(?m)^(kind = .*)$', lambda m: m.group(1) + '\nmoonstone = ' + sys.argv[1], text, count=1)
open(path, "w").write(text)
PY
}

expect_failure() {
    local output_file="$1"
    shift
    if "$@" >"${output_file}" 2>&1; then
        echo "✗ expected failure: $*"
        cat "${output_file}"
        exit 1
    fi
}

# ── [package].moonstone ─────────────────────────────────────────────────────
set_requirement '">=0.1"'
list_output=$(moon list)
assert_contains "${list_output}" "Project: version-contract" "a satisfied requirement is accepted"
assert_contains "$(moon manifest export --json)" '"moonstone":">=0.1"' "manifest export exposes the requirement"

# A command that rewrites the manifest keeps the requirement.
moon registry add --name mirror --url "${WORKDIR}/mirror" >/dev/null
assert_file_contains "${WORKDIR}/project/moonstone.toml" 'moonstone = ">=0.1"'
moon registry remove mirror >/dev/null

set_requirement '">=99.0"'
expected="Error: project 'version-contract' requires Moonstone >=99.0 ([package].moonstone in moonstone.toml), but this is Moonstone ${RUNNING}."
cd subdir
for command in "list" "sync" "run scripts/dev.lua" "add inspect --no-sync"; do
    # shellcheck disable=SC2086
    expect_failure "${WORKDIR}/out.txt" moon ${command}
    assert_contains "$(cat "${WORKDIR}/out.txt")" "${expected}" "moon ${command} names the requirement"
    assert_contains "$(cat "${WORKDIR}/out.txt")" "Next: Update Moonstone with \`moon self update --apply\`, then retry." "moon ${command} names the fix"
done
cd ..

# exec finds the project by its environment, not its manifest; same check.
mkdir -p .moonstone/env
printf 'not read before the requirement check\n' > .moonstone/env/env.toml
expect_failure "${WORKDIR}/out.txt" moon exec -- true
assert_contains "$(cat "${WORKDIR}/out.txt")" "${expected}" "moon exec names the requirement"
rm -rf .moonstone/env

json_error=$(moon sync --json 2>&1 || true)
assert_json_valid "${json_error}"
assert_ndjson_terminator "${json_error}"
assert_last_json_field "${json_error}" "kind" "ERROR"
assert_last_json_field "${json_error}" "value" "error.ProjectRequiresNewerMoonstone"
assert_last_json_field "${json_error}" "data.kind" "requires_newer_moonstone"
assert_last_json_field "${json_error}" "data.subject" "project"
assert_last_json_field "${json_error}" "data.project" "version-contract"
assert_last_json_field "${json_error}" "data.requirement" ">=99.0"
assert_last_json_field "${json_error}" "data.running_version" "${RUNNING}"

set_requirement '"soon"'
expect_failure "${WORKDIR}/out.txt" moon list
assert_contains "$(cat "${WORKDIR}/out.txt")" 'moonstone.toml [package].moonstone = "soon" is not a version requirement' "a malformed requirement is rejected"

set_requirement ''

# ── moonstone.lock generated_by ─────────────────────────────────────────────
moon add inspect@3.1.3 --no-sync >/dev/null
moon sync >/dev/null
assert_file_contains "${WORKDIR}/project/moonstone.lock" "generated_by = \"${RUNNING}\""
test "$(sed -n 2p moonstone.lock)" = "generated_by = \"${RUNNING}\""
cp moonstone.lock "${WORKDIR}/written.lock"

# Replaying leaves the lockfile as is.
moon sync >/dev/null
cmp moonstone.lock "${WORKDIR}/written.lock"

# Re-resolving to the same content keeps the lockfile byte for byte, including
# a generated_by from another Moonstone: the stamp changes only with content.
moon sync --update >/dev/null
sed -i.bak 's/^generated_by = .*/generated_by = "0.11.0"/' moonstone.lock
cp moonstone.lock "${WORKDIR}/resolved.lock"
moon sync --update >/dev/null
cmp moonstone.lock "${WORKDIR}/resolved.lock"
echo "✓ generated_by does not churn when the content is unchanged"

# A lockfile a newer Moonstone wrote, which this one cannot verify.
python3 - <<'PY'
import re
path = "moonstone.lock"
text = open(path).read()
text = re.sub(r'(?m)^generated_by = .*$', 'generated_by = "99.0.0"', text)
text = re.sub(r'(?m)^realization_hash = "b3:[0-9a-f]+"$', 'realization_hash = "b3:' + "0" * 64 + '"', text, count=1)
open(path, "w").write(text)
PY
cp moonstone.lock "${WORKDIR}/newer.lock"
lock_expected="Error: moonstone.lock was written by Moonstone 99.0.0; this is Moonstone ${RUNNING}, which cannot read it (RealizationHashMismatch)."
expect_failure "${WORKDIR}/out.txt" moon sync
assert_contains "$(cat "${WORKDIR}/out.txt")" "${lock_expected}" "sync names the newer lockfile writer"
assert_contains "$(cat "${WORKDIR}/out.txt")" "moon self update --apply" "sync names the fix"
cmp moonstone.lock "${WORKDIR}/newer.lock"

lock_json=$(moon lock export --json 2>&1 || true)
assert_json_valid "${lock_json}"
assert_last_json_field "${lock_json}" "value" "error.LockfileRequiresNewerMoonstone"
assert_last_json_field "${lock_json}" "data.subject" "lockfile"
assert_last_json_field "${lock_json}" "data.generated_by" "99.0.0"
assert_last_json_field "${lock_json}" "data.cause" "RealizationHashMismatch"
assert_last_json_field "${lock_json}" "data.running_version" "${RUNNING}"

# The same damage in a lockfile this Moonstone wrote is not blamed on a version.
sed -i.bak "s/^generated_by = .*/generated_by = \"${RUNNING}\"/" moonstone.lock
expect_failure "${WORKDIR}/out.txt" moon sync
assert_contains "$(cat "${WORKDIR}/out.txt")" "RealizationHashMismatch" "own lockfile keeps its error"
if grep -q "written by Moonstone" "${WORKDIR}/out.txt"; then
    echo "✗ a lockfile from this Moonstone must not be reported as newer"
    cat "${WORKDIR}/out.txt"
    exit 1
fi

# A lockfile format this Moonstone does not know.
printf 'lockfile_version = 4\n\n[[future]]\nname = "x"\n' > moonstone.lock
expect_failure "${WORKDIR}/out.txt" moon sync
assert_contains "$(cat "${WORKDIR}/out.txt")" "moonstone.lock has lockfile_version 4, written by a newer Moonstone; this is Moonstone ${RUNNING}, which reads lockfile_version 2 to 3." "an unknown lockfile_version names the cause"
