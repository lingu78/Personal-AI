#!/usr/bin/env bash
# Builds build/Personal AI.app from App/PersonalAI.xcodeproj and signs it ad hoc with the
# Hardened Runtime, so local runs behave like the notarized app (no JIT, no unsigned memory,
# library validation on). For a signed, notarized DMG use scripts/release.sh.
#
# Usage: scripts/build-app.sh [Debug|Release]
set -euo pipefail

CONFIG="${1:-Release}"
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
DERIVED="$ROOT/.build/xcode-app"
APP_NAME="Personal AI.app"
OUT="$ROOT/build"

cd "$ROOT"
xcodebuild -project App/PersonalAI.xcodeproj -scheme "Personal AI" \
  -configuration "$CONFIG" \
  -destination 'platform=macOS,arch=arm64' \
  -derivedDataPath "$DERIVED" \
  -skipMacroValidation -skipPackagePluginValidation \
  ENABLE_DEBUG_DYLIB=NO \
  build

mkdir -p "$OUT"
rm -rf "$OUT/$APP_NAME"
# ditto keeps the bundle's symlinks, extended attributes and signature layout intact.
ditto "$DERIVED/Build/Products/$CONFIG/$APP_NAME" "$OUT/$APP_NAME"

# Xcode turns the Hardened Runtime off for ad hoc signatures; sign again with it on.
# (ENABLE_DEBUG_DYLIB=NO above keeps Debug builds in one executable: library validation would
# refuse Xcode's separate ad hoc "Personal AI.debug.dylib".)
codesign --force --options runtime \
  --entitlements "$ROOT/App/Config/PersonalAI.entitlements" \
  --sign - "$OUT/$APP_NAME"
codesign --verify --strict --verbose=2 "$OUT/$APP_NAME"

echo "Built $OUT/$APP_NAME"
