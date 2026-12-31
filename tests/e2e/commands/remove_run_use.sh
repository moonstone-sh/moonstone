#!/usr/bin/env bash
set -euo pipefail

PROJECT_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)"
export PATH="$PROJECT_ROOT/zig-out/bin:$PATH"
source "${PROJECT_ROOT}/tests/scripts/lib/assert.sh"

WORKDIR=$(mktemp -d)
trap 'rm -rf "$WORKDIR"' EXIT
mkdir -p "${WORKDIR}/project/subdir"
cd "${WORKDIR}/project"

moon init . --name rru-contract --no-git
moon set lua@5.4 --no-sync
moon init ../inspect --name inspect --kind lib --no-git --no-sync
moon add path:../inspect --no-sync
moon sync

mkdir -p scripts
echo 'print("hello-from-contract")' > scripts/hello.lua
echo 'print(("args:<%s><%s><%s>"):format(arg[1], arg[2], arg[3]))' > scripts/args.lua

cd subdir
run_output=$(moon run scripts/hello.lua)
assert_contains "${run_output}" "hello-from-contract" "run discovers parent script"

args_output=$(moon run scripts/args.lua -- "hello world" --flag tail)
assert_contains "${args_output}" "args:<hello world><--flag><tail>" "run forwards args after --"

moon set lua@5.4 --no-sync

moon remove inspect
assert_file_not_contains "${WORKDIR}/project/moonstone.toml" '"inspect"'
assert_file_not_contains "${WORKDIR}/project/moonstone.lock" 'name = "inspect"'

missing_output=$(moon run missing.lua 2>&1 || true)
assert_contains "${missing_output}" "moon run --list" "missing script error"

cd "$WORKDIR"
if moon remove inspect --no-sync >outside.out 2>&1; then
  echo "✗ remove outside project should fail"
  exit 1
fi
assert_contains "$(cat outside.out)" "not inside a Moonstone project" "remove outside project error"
