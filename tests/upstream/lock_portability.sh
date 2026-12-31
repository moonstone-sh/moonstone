#!/usr/bin/env bash
# Network integration test. Both runtimes must exist in the registry.
set -euo pipefail
root="$(cd "$(dirname "$0")/../.." && pwd)"
moon="$root/zig-out/bin/moon"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
case "$(uname -m)-$(uname -s)" in
    x86_64-Linux) other=aarch64-linux-gnu ;;
    *) other=x86_64-linux-gnu ;;
esac

export MOONSTONE_HOME="$work/author"
"$moon" init "$work/project" --name portability --interpreter lua@5.4 --no-git --no-sync
cd "$work/project"
"$moon" sync
"$moon" sync --check
before="$(cksum moonstone.lock)"
if "$moon" sync --check --target "$other" > "$work/missing" 2>&1; then
    echo "check accepted a missing target" >&2
    exit 1
fi
grep -q "$other" "$work/missing"
if "$moon" sync --locked --target "$other" > "$work/locked" 2>&1; then
    echo "locked replay accepted a missing target" >&2
    exit 1
fi
[[ "$(cksum moonstone.lock)" == "$before" ]]
"$moon" sync --target "$other"
both="$(cksum moonstone.lock)"
[[ "$before" != "$both" ]]
"$moon" sync --check --target "$other"
"$moon" sync --locked --offline --target "$other"
"$moon" sync --locked --offline

# Model a second developer with only the host runtime cached.
export MOONSTONE_HOME="$work/consumer"
"$moon" sync --locked
"$moon" sync --check
if "$moon" sync --check --target "$other" > "$work/uncached" 2>&1; then
    echo "check accepted an uncached foreign runtime" >&2
    exit 1
fi
grep -q 'lockfile_artifacts' "$work/uncached"
"$moon" sync --target "$other" --locked
"$moon" sync --check --target "$other"
"$moon" sync --locked --offline
[[ "$(cksum moonstone.lock)" == "$both" ]]
echo "PASS: lock profiles replay unchanged and check only their own artifacts"
