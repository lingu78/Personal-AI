#!/usr/bin/env bash
# Builds build/Personal AI.app from App/PersonalAI.xcodeproj and signs it with the Hardened
# Runtime, so local runs behave like the notarized app (no JIT, no unsigned memory, library
# validation on). For a signed, notarized DMG use scripts/release.sh.
#
# Usage: scripts/build-app.sh [Debug|Release]
#
# Signing: macOS remembers what you allowed in Privacy & Security (Calendar, Contacts, Reminders,
# controlling Mail and Notes) for an app's code signature. An ad hoc signature is different for
# every build, so macOS would forget those answers after each new build, and scheduled tasks
# would fail until you allowed access again. A certificate keeps the same identity across builds.
#   SIGN_IDENTITY=-                     ad hoc (CI, or a Mac without a certificate)
#   SIGN_IDENTITY=<name or SHA-1 hash>  that certificate
# Without SIGN_IDENTITY: the first "Apple Development" certificate in your keychain (Xcode creates
# one when you add your Apple ID under Settings → Accounts), otherwise ad hoc.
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

if [ -z "${SIGN_IDENTITY:-}" ]; then
  SIGN_IDENTITY="$(security find-identity -v -p codesigning 2>/dev/null | awk '/"Apple Development: /{print $2; exit}')"
  SIGN_IDENTITY="${SIGN_IDENTITY:--}"
fi

# Xcode builds with an ad hoc signature and turns the Hardened Runtime off for it; sign again with
# the identity above and the Hardened Runtime on. No secure timestamp: this build is for this Mac,
# and leaving it out keeps the build offline.
# (ENABLE_DEBUG_DYLIB=NO above keeps Debug builds in one executable: library validation would
# refuse Xcode's separate ad hoc "Personal AI.debug.dylib".)
codesign --force --options runtime --timestamp=none \
  --entitlements "$ROOT/App/Config/PersonalAI.entitlements" \
  --sign "$SIGN_IDENTITY" "$OUT/$APP_NAME"
codesign --verify --strict --verbose=2 "$OUT/$APP_NAME"

if [ "$SIGN_IDENTITY" = "-" ]; then
  echo "Built $OUT/$APP_NAME (ad hoc: macOS asks again for Calendar, Contacts and the like after each new build)"
else
  echo "Built $OUT/$APP_NAME (signed with a certificate: macOS keeps your privacy answers across builds)"
fi
