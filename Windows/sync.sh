#!/bin/bash
# Copies the engine sources of the Mac app into Core/Engine (run before swift build). Each copy gets
# `import NebulistPortable` in front of its first line (a comment), so line numbers stay the same.
# Also builds Core/Generated/WebAssets.swift from the web interface in Web/.
set -euo pipefail
cd "$(dirname "$0")"
rm -rf Core/Engine && mkdir -p Core/Engine
grep -v '^#' core-files.txt | while read -r f; do
  [ -n "$f" ] || continue
  { printf 'import NebulistPortable '; cat "../Sources/$f"; } > "Core/Engine/$f"
done
echo "Engine: $(ls Core/Engine | wc -l | tr -d ' ') files"
bash web-assets.sh
