#!/bin/bash
# Copies the engine sources of the Mac app into Core/Engine (run before swift build).
set -euo pipefail
cd "$(dirname "$0")"
rm -rf Core/Engine && mkdir -p Core/Engine
grep -v '^#' core-files.txt | while read -r f; do [ -n "$f" ] && cp "../Sources/$f" "Core/Engine/$f"; done
echo "Engine: $(ls Core/Engine | wc -l | tr -d ' ') files"
