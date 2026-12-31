#!/usr/bin/env bash
set -euo pipefail

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
cd "$work"
moon init helper --name helper --kind lib --no-sync --no-git
mkdir -p helper/src
echo 'return 42' >helper/src/helper.lua
moon init demo --name demo --no-sync --no-git --interpreter lua@5.4
cd demo

expect_stale() {
    local before output
    before=$(cat .moonstone/env/profile.revision)
    if output=$(moon sync --check --offline --json); then
        echo "sync --check accepted a stale projection" >&2
        exit 1
    fi
    [[ "$output" == *'error.LockfileOutOfSync'* ]]
    [[ "$before" == "$(cat .moonstone/env/profile.revision)" ]]
}

moon sync --offline
moon sync --check --offline
moon add path:../helper --no-sync --offline
expect_stale
moon sync --offline
moon sync --check --offline
moon sync --locked --offline
moon sync --check --offline
moon exec -- lua -e 'assert(require("helper") == 42)'

moon init ../second --name second --kind lib --no-sync --no-git
moon add path:../second --no-sync --offline
moon sync --offline
grep -q '^requirements_hash = "b3:' moonstone.lock
moon remove helper --no-sync
expect_stale

# A fresh checkout cannot rely on the old environment to detect a removed
# direct dependency. Preserve the exact lock as committed by the author.
mkdir ../checkout
cp moonstone.toml moonstone.lock ../checkout/
(
    cd ../checkout
    if moon sync --locked --offline >locked.log 2>&1; then
        echo "locked replay accepted a removed dependency" >&2
        exit 1
    fi
    cmp moonstone.lock ../demo/moonstone.lock
    test ! -e .moonstone/env
    moon sync --offline
    moon sync --check --offline
    grep -q '^name = "second"' moonstone.lock
    if grep -q '^name = "helper"' moonstone.lock; then
        echo "ordinary sync retained a removed dependency" >&2
        exit 1
    fi
    cp moonstone.lock before.lock
    moon sync --locked --offline
    cmp before.lock moonstone.lock
)
moon sync --offline
moon sync --check --offline
moon exec -- lua -e 'assert(not pcall(require, "helper"))'

moon remove second --no-sync
moon sync --offline

# After both profiles exist, selecting the other without syncing must still
# fail even though its runtime is in the store and the current links work.
moon set luajit@2.1 --no-sync
moon sync --offline
moon sync --check --offline
moon set lua@5.4 --no-sync
expect_stale
moon sync --offline
moon sync --check --offline
