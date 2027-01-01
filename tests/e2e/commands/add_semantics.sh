#!/usr/bin/env bash
set -euo pipefail

source "${PROJECT_ROOT}/tests/scripts/lib/assert.sh"

WORKDIR=$(mktemp -d)
trap 'rm -rf "$WORKDIR"' EXIT
cd "${WORKDIR}"

moon init . --name add-contract --no-git --no-sync
moon set lua@5.4 --no-sync

test ! -e moonstone.lock
moon add inspect@3.1.2 --no-sync
assert_file_contains moonstone.toml 'name = "inspect"'
assert_file_contains moonstone.toml 'constraint = "^3.1.2"'
test ! -e moonstone.lock

moon add inspect@3.1.3 --save-exact --no-sync
assert_file_contains moonstone.toml 'name = "inspect"'
assert_file_contains moonstone.toml 'constraint = "3.1.3"'

moon add luassert@1.9.0 --save-tilde --dev --no-sync
assert_file_contains moonstone.toml 'name = "luassert"'
assert_file_contains moonstone.toml 'constraint = "~1.9.0"'
assert_file_contains moonstone.toml 'role = "dev"'

before=$(cat moonstone.toml)
moon add synthetic-make-module --dry-run --no-sync
if [[ "$(cat moonstone.toml)" != "${before}" ]]; then
  echo "✗ dry-run changed moonstone.toml"
  exit 1
fi

if moon add definitely-not-a-real-package --no-sync >missing.out 2>&1; then
  echo "✗ missing package should fail"
  exit 1
fi
assert_contains "$(cat missing.out)" "no versions of definitely-not-a-real-package match (*)" "missing package error"
