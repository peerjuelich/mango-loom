#!/bin/bash
# Build (if needed) and launch Mango Loom.
set -euo pipefail
cd "$(dirname "$0")"
./build.sh
open "build/Mango Loom.app"
