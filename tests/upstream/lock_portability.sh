#!/usr/bin/env bash
# Public Lua runtime registry integration. Same scenario as native CI.
set -euo pipefail
root="$(cd "$(dirname "$0")/../.." && pwd)"
exec python3 "$root/tests/platform/lock_replay.py" "$@"
