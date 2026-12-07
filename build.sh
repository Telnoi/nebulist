#!/bin/bash
# Nebulist — build script
# Copyright (C) 2026 Bernd Zweverink
# SPDX-License-Identifier: GPL-3.0-or-later
#
# Builds build/Nebulist.app from the Swift sources: one universal app that runs on every Mac with
# macOS 13 Ventura or later, Apple Silicon (arm64) and Intel (x86_64) alike.
#
#   bash build.sh             universal app (Apple Silicon + Intel)
#   bash build.sh --native    only for the processor of this Mac (faster, for testing)
#   bash build.sh --release   universal app + dist/Nebulist-<version>-macOS-universal.tar.xz / .zip (+ .sha256)
#
# Needs Xcode or the Command Line Tools (xcode-select --install).
set -euo pipefail
cd "$(dirname "$0")"

MODE="${1:-}"
MIN_MACOS="13.0"
APP="build/Nebulist.app"
BIN="$APP/Contents/MacOS/Nebulist"

if ! command -v swiftc >/dev/null 2>&1; then
  echo "Swift compiler not found. Install the Command Line Tools with:  xcode-select --install"
  exit 1
fi

if [ "$MODE" = "--native" ]; then
  ARCHS="$(uname -m)"
else
  ARCHS="arm64 x86_64"
fi

rm -rf build
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources" build/obj

SLICES=()
for ARCH in $ARCHS; do
  echo "Compiling for ${ARCH} (macOS ${MIN_MACOS} and later)..."
  swiftc -O -swift-version 5 -parse-as-library \
    -target "${ARCH}-apple-macos${MIN_MACOS}" \
    -module-cache-path "build/obj/cache-${ARCH}" \
    -framework SwiftUI -framework AppKit -framework Accelerate -framework ImageIO -framework CoreGraphics -lcompression \
    Sources/*.swift -o "build/obj/Nebulist-${ARCH}"
  SLICES+=("build/obj/Nebulist-${ARCH}")
done

if [ "${#SLICES[@]}" -gt 1 ]; then
  lipo -create "${SLICES[@]}" -output "$BIN"
else
  cp "${SLICES[0]}" "$BIN"
fi

cp Info.plist "$APP/Contents/Info.plist"
if [ -f Resources/AppIcon.icns ]; then cp Resources/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"; fi
# the licence and the credits travel with the app
for f in LICENSE THIRD_PARTY_NOTICES.md README.md; do
  if [ -f "$f" ]; then cp "$f" "$APP/Contents/Resources/$f"; fi
done
# Sign with a stable certificate when there is one, so macOS recognises every new build as the same app
# (Keychain "Always Allow" then lasts across rebuilds). Order: $NEBULIST_SIGN_IDENTITY, a certificate
# named "Nebulist Development", an Apple Development or Developer ID certificate, else ad hoc ("-").
SIGN_ID="${NEBULIST_SIGN_IDENTITY:-}"
if [ -z "$SIGN_ID" ]; then
  IDS=$(security find-identity -p codesigning 2>/dev/null || true)
  for want in "Nebulist Development" "Apple Development" "Developer ID Application"; do
    SIGN_ID=$(printf '%s\n' "$IDS" | grep -m1 "\"$want" | sed -E 's/^ *[0-9]+\) ([0-9A-F]{40}) .*/\1/' || true)
    [ -n "$SIGN_ID" ] && break
  done
fi
if [ -n "$SIGN_ID" ] && codesign --force --sign "$SIGN_ID" "$APP" >/dev/null 2>&1; then
  echo "Signed with: $(security find-identity -p codesigning 2>/dev/null | grep -m1 "$SIGN_ID" | sed -E 's/.*"(.*)".*/\1/')"
else
  codesign --force --sign - "$APP" >/dev/null
  echo "Signed ad hoc (macOS may ask for Keychain access again after each build; see README: Development signing)."
fi

echo
echo "Built: $(pwd)/$APP"
lipo -info "$BIN"

if [ "$MODE" = "--release" ]; then
  VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' Info.plist)"
  BASE="dist/Nebulist-${VERSION}-macOS-universal"
  mkdir -p dist
  rm -f "$BASE.zip" "$BASE.tar.xz" "$BASE".*.sha256
  # .tar.xz: smallest download (Finder unpacks it with a double-click); .zip: the familiar format
  tar -cJf "$BASE.tar.xz" -C build Nebulist.app
  ditto -c -k --sequesterRsrc --keepParent "$APP" "$BASE.zip"
  (cd dist && for f in "$(basename "$BASE").tar.xz" "$(basename "$BASE").zip"; do shasum -a 256 "$f" > "$f.sha256"; done)
  echo "Release downloads:"
  ls -lh "$BASE.tar.xz" "$BASE.zip"
  cat "$BASE.tar.xz.sha256" "$BASE.zip.sha256"
fi

echo "Open it with:  open $APP"
