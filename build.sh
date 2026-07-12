#!/usr/bin/env bash
# Build and run the survival terrain demo.
#   ./build.sh          play
#   ./build.sh smoke    run ~3s then auto-exit (headless smoke test)
set -euo pipefail
cd "$(dirname "$0")"
odin build . -out:surivial
./surivial "$@"
