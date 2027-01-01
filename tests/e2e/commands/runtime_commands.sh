#!/usr/bin/env bash
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)"
MOON="${MOON_BIN:-${ROOT}/zig-out/bin/moon}"
WORK="$(mktemp -d /tmp/moon-runtime-commands.XXXXXX)"
trap 'if [[ ${KEEP_WORK:-0} == 1 ]]; then echo "Fixture: $WORK"; else rm -rf "$WORK"; fi' EXIT
export MOONSTONE_HOME="$WORK/home"
export MOONSTONE_NO_PROGRESS=1
mkdir -p "$WORK/project" "$WORK/source/bin"
printf '#!/bin/sh\nprintf "fixture runtime\\n"\n' > "$WORK/source/bin/lua"
chmod +x "$WORK/source/bin/lua"
tar -czf "$WORK/runtime.tar.gz" -C "$WORK/source" .
"$MOON" registry init --file "$WORK/registry" --name runtimes >/dev/null
publish_runtime() {
    local name=$1 version=$2 abi=$3
    printf '#!/bin/sh\nprintf "%s %s\\n"\n' "$name" "$version" > "$WORK/source/bin/lua"
    chmod +x "$WORK/source/bin/lua"
    tar -czf "$WORK/runtime.tar.gz" -C "$WORK/source" .
    cat > "$WORK/package.toml" <<TOML
[package]
name = "moonstone/$name"
version = "$version"
kind = "runtime"
[[artifacts]]
id = "any"
kind = "runtime"
target = "any"
lua_abi = "$abi"
format = "tar.gz"
url = "placeholder.tar.gz"
hash = "b3:placeholder"
[artifacts.materialize]
type = "archive"
[[artifacts.provides]]
kind = "runtime"
name = "$name"
version = "$version"
lua_abi = "$abi"
[[artifacts.provides]]
kind = "bin"
name = "lua"
path = "bin/lua"
TOML
    "$MOON" registry --file "$WORK/registry" publish --descriptor "$WORK/package.toml" --artifact "$WORK/runtime.tar.gz" >/dev/null
}
publish_runtime lua 5.4.123 5.4
publish_runtime luajit 2.1.0-beta3 5.1
"$MOON" add --global lua@5.4.123 --registry "file://$WORK/registry" --json > "$WORK/install.jsonl"
python3 - "$WORK/install.jsonl" <<'PY'
import sys,json
rows=[json.loads(line) for line in open(sys.argv[1])]
assert rows[-1]['terminator'] and rows[-1]['kind']=='RESULT'
PY
"$MOON" add --global luajit@2.1.0-beta3 --registry "file://$WORK/registry" >/dev/null
cd "$WORK/project"
"$MOON" init . --name runtime-contract --interpreter lua@5.4.123 --no-sync --no-git >/dev/null
short_help=$("$MOON" --help)
full_help=$("$MOON" --help all)
[[ "$short_help" == "$("$MOON")" ]]
[[ "$(grep -c '^  moon ' <<<"$short_help")" == 7 ]]
for command in sync run init add remove use exec; do
    grep -Eq "^  moon $command " <<<"$short_help"
    grep -Eq "^  $command " <<<"$full_help"
done
grep -q '^  manifest ' <<<"$full_help"
if grep -q '^  set ' <<<"$full_help"; then exit 1; fi
"$MOON" set lua@5.4.123 --no-sync --json > "$WORK/legacy.jsonl"
grep -q '"command":"set"' "$WORK/legacy.jsonl"
"$MOON" use luajit@2.1.0-beta3 --no-sync --json > "$WORK/use.jsonl"
grep -q '"command":"use"' "$WORK/use.jsonl"
grep -q 'name = "luajit"' moonstone.toml
grep -q 'abi = "5.1"' moonstone.toml
if "$MOON" remove luajit --no-sync > "$WORK/primary-remove.log" 2>&1; then
    echo 'Project removal silently replaced the primary runtime' >&2; exit 1
fi
grep -q 'moon use' "$WORK/primary-remove.log"
"$MOON" use --global luajit@2.1.0-beta3 --json > "$WORK/global.jsonl"
# The shared TOML editor creates the config even in a fresh home.
"$MOON" config show > "$WORK/config-paths"
config_file=$(sed -n 's/^ *Config File: *//p' "$WORK/config-paths")
grep -q 'default_runtime = "luajit-2.1.0-beta3"' "$config_file"
if "$MOON" remove --global luajit@2.1.0-beta3 --json > "$WORK/blocked.jsonl"; then
    echo 'Removed a globally selected runtime' >&2; exit 1
fi
grep -q 'InterpreterStillReferenced' "$WORK/blocked.jsonl"
"$MOON" use --global lua@5.4.123 >/dev/null
"$MOON" sync > "$WORK/sync.log" 2>&1 || { cat "$WORK/sync.log"; exit 1; }
if "$MOON" remove --global luajit@2.1.0-beta3 --json > "$WORK/project-blocked.jsonl"; then
    echo 'Removed a project-referenced runtime' >&2; exit 1
fi
grep -q 'InterpreterStillReferenced' "$WORK/project-blocked.jsonl"
protected_hash=$(sed -n 's/^artifact_hash = "\(.*\)"/\1/p' moonstone.lock | head -1)
"$MOON" store prune --dry-run > "$WORK/prune.log"
if grep -Fq "Would GC: $protected_hash" "$WORK/prune.log"; then
    echo 'Prune ignored the registered project lock' >&2; exit 1
fi
"$MOON" use lua@5.4.123 >/dev/null
# Retained lock profiles still own their runtimes after switching the active one.
if "$MOON" remove --global luajit@2.1.0-beta3 --json > "$WORK/profile-blocked.jsonl"; then
    echo 'Removed a runtime retained by a lock profile' >&2; exit 1
fi
# Each child syncs independently.
"$MOON" init child --name workspace-child --interpreter lua@5.4.123 --no-sync --no-git >/dev/null
"$MOON" -C child sync --offline --json > "$WORK/workspace.log" 2>&1 || { cat "$WORK/workspace.log"; exit 1; }
test -f child/moonstone.lock
python3 - "$WORK/workspace.log" <<'PY_WORKSPACE'
import json,sys
rows=[json.loads(line) for line in open(sys.argv[1])]
assert sum(r['terminator'] for r in rows)==1
assert rows[-1]['value']=='sync.complete'
assert [r['seq'] for r in rows]==list(range(1,len(rows)+1))
PY_WORKSPACE
"$MOON" -C "$WORK/project/child" exec -- lua > "$WORK/orbit-exec"
grep -q 'lua 5.4.123' "$WORK/orbit-exec"
if "$MOON" --orbit child sync --all > /dev/null 2>&1; then echo 'Retired selector accepted' >&2; exit 1; fi
if "$MOON" completions --complete "moon " | grep -Fx orbit; then exit 1; fi
if "$MOON" --help | grep -w orbit; then exit 1; fi
if "$MOON" --orbit=child exec -- lua >/dev/null 2>&1; then exit 1; fi
# Link registration and dependency removal never delete the source project.
"$MOON" -C child link >/dev/null
"$MOON" add link:workspace-child --no-sync >/dev/null
"$MOON" remove workspace-child --no-sync >/dev/null
if "$MOON" remove --global link:workspace-child link:missing > /dev/null 2>&1; then exit 1; fi
"$MOON" store list --links --json > "$WORK/links.jsonl"
grep -q workspace-child "$WORK/links.jsonl"
"$MOON" remove --global link:workspace-child --json > "$WORK/unlink.jsonl"
test -f child/moonstone.toml
# Exact selectors and fuzzy search share provenance-rich NDJSON output.
"$MOON" store list --query moonstone/lua --kind runtime --json > "$WORK/list.jsonl"
python3 - "$WORK/list.jsonl" <<'PY_LIST'
import sys,json
rows=[json.loads(line) for line in open(sys.argv[1])]
assert rows[0]['kind']=='START' and rows[-1]['terminator']
artifacts=[r['data'] for r in rows if r['kind']=='STATUS']
assert artifacts and all('source_hash' in r and 'warnings' in r for r in artifacts)
assert rows[-1]['data']['count']==len(artifacts)
PY_LIST
"$MOON" store prune --compact --dry-run > "$WORK/compact-plan"
if grep -q 'Index compacted' "$WORK/compact-plan"; then exit 1; fi
"$MOON" store prune --compact > "$WORK/compact"
grep -q 'Index compacted' "$WORK/compact"
for legacy in 'store query' 'index vacuum' 'orbit list' 'orbit sync' 'orbit exec' 'orbit run'; do
    if "$MOON" $legacy > /dev/null 2>&1; then echo "Legacy command still public: $legacy" >&2; exit 1; fi
done
# Dispose of the complete fixture project; there are now no project references.
cd "$WORK"
rm -rf "$WORK/project"
"$MOON" remove --global luajit@2.1.0-beta3 --json > "$WORK/removed.jsonl"
"$MOON" store list --interpreters > "$WORK/installed"
if grep -q '2.1.0-beta3' "$WORK/installed"; then echo 'Removed runtime remains indexed' >&2; exit 1; fi
if "$MOON" interpreter set lua@5.4 --no-sync > /dev/null 2>&1; then echo 'Old interpreter group remains public' >&2; exit 1; fi
env MOONSTONE_HOME="$WORK/dry-run-home" "$MOON" add --global lua@5.4 --dry-run --json > "$WORK/plan.jsonl"
test ! -e "$WORK/dry-run-home"
if "$MOON" add --global lua@5.4 moonstone/ballad --dry-run > /dev/null 2>&1; then echo 'Mixed global runtime mutation accepted' >&2; exit 1; fi
printf 'Runtime command consolidation passed\n'
