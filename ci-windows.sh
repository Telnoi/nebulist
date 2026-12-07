#!/bin/bash
# Nebulist — sends the current sources to the 'windows' branch on GitHub, without touching main or your files.
# GitHub then builds the Windows and Linux versions of the engine and checks that the Mac app still builds.
# Results: the Actions tab of the repository; the Windows download is attached to each run.
set -euo pipefail
cd "$(dirname "$0")"
git rev-parse --git-dir >/dev/null 2>&1 || { echo "Not a git repository: run publish.sh once first."; exit 1; }

# GitHub only accepts a workflow file from a sign-in that may change workflows (asked once, in the browser)
if command -v gh >/dev/null 2>&1 && ! gh auth status 2>&1 | grep -q "workflow"; then
  echo "GitHub needs permission to update the build workflow (once). A browser window opens:"
  gh auth refresh -h github.com -s workflow
fi

# commit the working tree onto 'windows' through a separate index: main, its history and the files stay as they are
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
export GIT_INDEX_FILE="$tmp/index"
git read-tree HEAD
git add -A
# the build workflow (kept in Windows/ci so it is not active on main) goes in only on this branch
blob="$(git hash-object -w Windows/ci/windows.yml)"
git update-index --add --cacheinfo "100644,$blob,.github/workflows/windows.yml"
tree="$(git write-tree)"
unset GIT_INDEX_FILE
parent="$(git rev-parse -q --verify refs/heads/windows || git rev-parse HEAD)"
if [ "$(git rev-parse "$parent^{tree}")" = "$tree" ]; then
  echo "Nothing new since the last Windows build; sending it again."
fi
commit="$(git commit-tree "$tree" -p "$parent" -m "Windows build $(date '+%Y-%m-%d %H:%M')")"
git update-ref refs/heads/windows "$commit"
git push -f -q origin windows
echo "Sent to the 'windows' branch ($(git rev-parse --short "$commit")). Building on GitHub now (about 10 minutes):"
echo "  $(git remote get-url origin | sed 's/\.git$//')/actions"
