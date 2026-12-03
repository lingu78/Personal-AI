#!/usr/bin/env bash
# Builds build/LocalAgent.app with xcodebuild (plain `swift build` cannot compile MLX's Metal
# shaders), copies SwiftPM resource bundles into Contents/Resources and signs the app
# ad hoc with the Hardened Runtime. Usage: scripts/build-app.sh [Debug|Release] [signing identity]
set -euo pipefail

CONFIG="${1:-Release}"
IDENTITY="${2:--}"   # "-" = ad hoc. Pass "Developer ID Application: …" for distribution.
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
DERIVED="$ROOT/.build/xcode"
APP="$ROOT/build/LocalAgent.app"

cd "$ROOT"
xcodebuild -scheme LocalAgent -configuration "$CONFIG" \
  -destination 'platform=macOS,arch=arm64' \
  -derivedDataPath "$DERIVED" \
  -skipMacroValidation -skipPackagePluginValidation \
  build

PRODUCTS="$DERIVED/Build/Products/$CONFIG"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$PRODUCTS/LocalAgent" "$APP/Contents/MacOS/LocalAgent"
cp "$ROOT/Sources/LocalAgent/Support/Info.plist" "$APP/Contents/Info.plist"

# Resource bundles: the model catalog, MLX's Metal library, swift-transformers data, …
shopt -s nullglob
for bundle in "$PRODUCTS"/*.bundle; do
  cp -R "$bundle" "$APP/Contents/Resources/"
done
# Some MLX versions look for the metallib next to the executable.
for lib in "$PRODUCTS"/*.metallib; do
  cp "$lib" "$APP/Contents/MacOS/"
done

# Notarization needs a secure timestamp; ad hoc signatures can't have one.
TIMESTAMP=()
if [ "$IDENTITY" != "-" ]; then TIMESTAMP=(--timestamp); fi

codesign --force --deep --options runtime ${TIMESTAMP[@]+"${TIMESTAMP[@]}"} \
  --entitlements "$ROOT/Sources/LocalAgent/Support/LocalAgent.entitlements" \
  --sign "$IDENTITY" "$APP"

echo "Built $APP"
