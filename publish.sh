#!/bin/bash
# Nebulist — publish to GitHub
# Copyright (C) 2026 Bernd Zweverink
# SPDX-License-Identifier: GPL-3.0-or-later
#
# Puts the source code on GitHub and makes a release with the universal app:
#   1. builds the universal app and its zip (build.sh --release)
#   2. creates the GitHub repository the first time (asks before making it public)
#   3. commits and pushes the source
#   4. tags the version from Info.plist (v1.0.0, …) and uploads the zip as a GitHub release
#
# Needs the GitHub command-line tool:  brew install gh   then once:  gh auth login
# Run it again after a change (raise CFBundleShortVersionString in Info.plist for a new release).
set -euo pipefail
cd "$(dirname "$0")"

REPO_NAME="${REPO_NAME:-nebulist}"
DESCRIPTION="Nebulist: guided astrophotography processing for macOS. Narrowband (SHO/HOO) and broadband (RGB, HaRGB) from DWARFLAB Draco, mono, colour or XISF stacks: survey-referenced background extraction, a graphics-chip preview and Retouch, from stack to signed, shareable image."

if ! command -v git >/dev/null 2>&1; then
  echo "git not found. Install the Command Line Tools with:  xcode-select --install"; exit 1
fi
if ! command -v gh >/dev/null 2>&1; then
  echo "The GitHub command-line tool is needed. Install it with:  brew install gh"
  echo "(Homebrew: https://brew.sh), then run this script again."; exit 1
fi
if ! gh auth status >/dev/null 2>&1; then
  echo "Sign in to GitHub once (a browser window opens):"
  gh auth login --web --git-protocol https
fi
GH_USER="$(gh api user -q .login)"
VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' Info.plist)"
TAG="v${VERSION}"
echo "GitHub account: ${GH_USER} · repository: ${REPO_NAME} · version: ${VERSION}"

# the README's links point to this account
sed -i '' "s#<your-github-name>#${GH_USER}#g; s#github.com/Telnoi/nebulist#github.com/${GH_USER}/${REPO_NAME}#g" README.md

# 1. build
bash build.sh --release
BASE="dist/Nebulist-${VERSION}-macOS-universal"
ASSETS=("$BASE.tar.xz" "$BASE.tar.xz.sha256" "$BASE.zip" "$BASE.zip.sha256")

# 2./3. repository and source
if [ ! -d .git ]; then git init -q -b main; fi
if [ -z "$(git config user.name || true)" ]; then
  git config user.name "$(gh api user -q '.name // .login')"
  git config user.email "$(gh api user -q '.id')+${GH_USER}@users.noreply.github.com"
fi
git add -A
git commit -q -m "Nebulist ${VERSION}" || echo "Nothing new to commit."

if ! git remote get-url origin >/dev/null 2>&1; then
  if gh repo view "${GH_USER}/${REPO_NAME}" >/dev/null 2>&1; then
    git remote add origin "https://github.com/${GH_USER}/${REPO_NAME}.git"
  else
    read -r -p "Create the PUBLIC repository github.com/${GH_USER}/${REPO_NAME}? [y/N] " ok
    [ "$ok" = "y" ] || [ "$ok" = "Y" ] || { echo "Stopped; nothing was published."; exit 1; }
    gh repo create "${REPO_NAME}" --public --description "${DESCRIPTION}" --source=. --remote=origin
    gh repo edit "${GH_USER}/${REPO_NAME}" --add-topic astrophotography --add-topic narrowband \
      --add-topic macos --add-topic swiftui --add-topic dwarflab >/dev/null || true
  fi
fi
git push -u origin main
# the repository's description follows the one above
gh repo edit "${GH_USER}/${REPO_NAME}" --description "${DESCRIPTION}" >/dev/null || true

# 4. release
if ! git rev-parse "${TAG}" >/dev/null 2>&1; then git tag -a "${TAG}" -m "Nebulist ${VERSION}"; fi
git push origin "${TAG}"
if gh release view "${TAG}" >/dev/null 2>&1; then
  gh release upload "${TAG}" "${ASSETS[@]}" --clobber
else
  sed "s/{VERSION}/${VERSION}/g; s#{REPO}#${GH_USER}/${REPO_NAME}#g" RELEASE_NOTES.md > dist/notes.md
  gh release create "${TAG}" "${ASSETS[@]}" --title "Nebulist ${VERSION}" --notes-file dist/notes.md
fi

echo
echo "Published: https://github.com/${GH_USER}/${REPO_NAME}"
echo "Release:   https://github.com/${GH_USER}/${REPO_NAME}/releases/tag/${TAG}"
