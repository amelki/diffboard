#!/bin/bash
# Opens Diffboard on the fake environment made by make-demo.sh (quits a running Diffboard first).
#   scripts/demo/run-demo.sh /tmp/diffboard-demo [path/to/Diffboard.app]
set -euo pipefail
DIR="$(cd "${1:?usage: run-demo.sh <dir> [app]}" && pwd -P)"
APP="${2:-$(cd "$(dirname "$0")/../.." && pwd)/build/Diffboard.app}"
pkill -x Diffboard || true
sleep 1
open -n "$APP" \
  --env DIFFBOARD_SCAN_ROOTS="$DIR/Code" \
  --env DIFFBOARD_CLAUDE_SESSIONS_DIR="$DIR/claude-sessions" \
  --env DIFFBOARD_CLAUDE_PROJECTS_DIR="$DIR/claude-projects" \
  --env DIFFBOARD_CACHE_DIR="$DIR/cache"
