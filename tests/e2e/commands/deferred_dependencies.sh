#!/usr/bin/env bash
# The public Lua 5.4 registry supplies a second target. The synthetic runtime
# is source-only and must be built on the host.
set -euo pipefail
repo="$(cd "$(dirname "$0")/../../.." && pwd)"
moon="${MOON_BIN:-$repo/zig-out/bin/moon}"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
cd "$work"
"$moon" init demo --name demo --no-git --no-sync --interpreter lua@5.4
"$moon" init helper --name helper --kind lib --no-git --no-sync --interpreter lua@5.4
"$moon" init fresh --name fresh --no-git --no-sync --interpreter lua@5.4
cd demo
"$moon" sync
if [[ -z "${MOONSTONE_REGISTRY_PATH:-}" ]]; then
    case "$(uname -m)-$(uname -s)" in
        x86_64-Linux) other=aarch64-linux-gnu ;;
        *) other=x86_64-linux-gnu ;;
    esac
    "$moon" sync --target "$other"
    grep -Fq "$other" moonstone.lock
fi
grep -q '^lockfile_version = 3$' moonstone.lock
snapshot() {
    cp moonstone.lock ../before.lock
    cp .moonstone/env/env.toml ../before.env
    env_inode="$(ls -di .moonstone/env | awk '{print $1}')"
}
unchanged() {
    cmp ../before.lock moonstone.lock
    cmp ../before.env .moonstone/env/env.toml
    test "$(ls -di .moonstone/env | awk '{print $1}')" = "$env_inode"
}

snapshot
cp moonstone.toml ../before.toml
"$moon" add path:../helper --offline --no-sync --dry-run
cmp ../before.toml moonstone.toml
unchanged
"$moon" add path:../helper --offline --no-sync >../add.log
grep -Fq 'constraint = "path:../helper"' moonstone.toml
grep -Fq 'moon sync' ../add.log
unchanged
if "$moon" sync --check >../stale.log 2>&1; then
    echo "check accepted the old lock after a deferred add" >&2
    exit 1
fi
unchanged
"$moon" remove helper --no-sync --json
if grep -Fq 'name = "helper"' moonstone.toml; then exit 1; fi
unchanged
"$moon" sync --locked --offline
cmp ../before.lock moonstone.lock

# Removal also leaves the last synced dependency in the lock and projection.
"$moon" add path:../helper --no-sync --offline --json
"$moon" sync --offline
grep -Fq 'name = "helper"' moonstone.lock
snapshot
"$moon" remove helper --no-sync
unchanged
"$moon" sync --offline
if grep -Fq 'name = "helper"' moonstone.lock; then exit 1; fi

cd ../fresh
"$moon" add path:../helper --offline --no-sync
test ! -e moonstone.lock
test ! -e .moonstone/env
"$moon" remove helper --no-sync
test ! -e moonstone.lock
test ! -e .moonstone/env
echo "PASS: deferred dependency edits preserve lock bytes and environment"
