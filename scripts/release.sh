#!/usr/bin/env bash
# Builds "Personal AI <version>.dmg" for other people: the app plus a shortcut to Applications.
#
#   TEAM_ID=ABCDE12345 scripts/release.sh
#       Archive, sign with your Developer ID Application certificate (Hardened Runtime, secure
#       timestamp), notarize and staple the app, build the DMG, then sign, notarize and staple
#       the DMG. The result opens on any Mac with Apple silicon and macOS 26 or later without
#       Gatekeeper warnings.
#
#   scripts/release.sh
#       Without TEAM_ID: a DMG for testing on this Mac, signed like scripts/build-app.sh does
#       (your Apple Development certificate if you have one, so macOS keeps your privacy answers
#       across builds; otherwise ad hoc). Other Macs refuse to open it (it isn't notarized).
#
# One-time setup, done by you because it needs your Apple account (see docs/SECURITY.md):
#   1. Xcode → Settings → Accounts: add your Apple ID, then Manage Certificates → + →
#      Developer ID Application.
#   2. Create an app-specific password at account.apple.com, then store it for notarytool:
#        xcrun notarytool store-credentials personal-ai-notary --apple-id <your Apple ID> --team-id <TEAM_ID>
#
# Environment:
#   TEAM_ID         Your 10-character Apple Developer team ID.
#   NOTARY_PROFILE  Keychain profile from step 2 (default: personal-ai-notary).
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
OUT="$ROOT/build"
WORK="$OUT/release"
APP_NAME="Personal AI.app"
TEAM_ID="${TEAM_ID:-}"
NOTARY_PROFILE="${NOTARY_PROFILE:-personal-ai-notary}"

cd "$ROOT"
rm -rf "$WORK"
mkdir -p "$WORK"

if [ -z "$TEAM_ID" ]; then
  echo "TEAM_ID is not set: building a DMG for this Mac only (not notarized)."
  scripts/build-app.sh Release
  APP="$WORK/$APP_NAME"
  ditto "$OUT/$APP_NAME" "$APP"
else
  if ! security find-identity -v -p codesigning | grep -q "Developer ID Application: .*($TEAM_ID)"; then
    echo "No \"Developer ID Application\" certificate for team $TEAM_ID in your keychain." >&2
    echo "Create one in Xcode → Settings → Accounts → Manage Certificates." >&2
    exit 1
  fi
  if ! xcrun notarytool history --keychain-profile "$NOTARY_PROFILE" >/dev/null 2>&1; then
    echo "The notarytool profile \"$NOTARY_PROFILE\" doesn't work. Create it with:" >&2
    echo "  xcrun notarytool store-credentials $NOTARY_PROFILE --apple-id <your Apple ID> --team-id $TEAM_ID" >&2
    exit 1
  fi

  echo "Archiving…"
  xcodebuild -project App/PersonalAI.xcodeproj -scheme "Personal AI" \
    -configuration Release \
    -destination 'generic/platform=macOS' \
    -derivedDataPath "$ROOT/.build/xcode-release" \
    -archivePath "$WORK/PersonalAI.xcarchive" \
    -skipMacroValidation -skipPackagePluginValidation \
    DEVELOPMENT_TEAM="$TEAM_ID" CODE_SIGN_STYLE=Manual CODE_SIGN_IDENTITY="Developer ID Application" \
    OTHER_CODE_SIGN_FLAGS="--timestamp" \
    -quiet archive

  echo "Exporting with Developer ID…"
  cp App/Config/ExportOptions.plist "$WORK/ExportOptions.plist"
  plutil -insert teamID -string "$TEAM_ID" "$WORK/ExportOptions.plist"
  xcodebuild -exportArchive \
    -archivePath "$WORK/PersonalAI.xcarchive" \
    -exportOptionsPlist "$WORK/ExportOptions.plist" \
    -exportPath "$WORK/export" \
    -quiet
  APP="$WORK/$APP_NAME"
  ditto "$WORK/export/$APP_NAME" "$APP"
fi

# The app must have the Hardened Runtime and exactly the documented entitlements.
codesign --verify --deep --strict --verbose=2 "$APP"
SIGNATURE="$(codesign -d --verbose=2 "$APP" 2>&1)"
grep -q "flags=.*runtime" <<<"$SIGNATURE" || { echo "The Hardened Runtime is off." >&2; exit 1; }
ENTITLEMENTS="$(codesign -d --entitlements - --xml "$APP" 2>/dev/null)"
for key in com.apple.security.automation.apple-events com.apple.security.personal-information.calendars \
  com.apple.security.personal-information.addressbook; do
  grep -q "$key" <<<"$ENTITLEMENTS" || { echo "Missing entitlement $key." >&2; exit 1; }
done

VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$APP/Contents/Info.plist")"
DMG="$OUT/Personal AI $VERSION.dmg"

if [ -n "$TEAM_ID" ]; then
  IDENTITY="$(sed -n 's/^Authority=\(Developer ID Application: .*\)$/\1/p' <<<"$SIGNATURE" | head -1)"

  # Notarize and staple the app itself too, so it opens offline after it's copied out of the DMG.
  echo "Notarizing the app (this takes a few minutes)…"
  ditto -c -k --keepParent "$APP" "$WORK/PersonalAI.zip"
  xcrun notarytool submit "$WORK/PersonalAI.zip" --keychain-profile "$NOTARY_PROFILE" --wait
  xcrun stapler staple "$APP"
fi

echo "Building the disk image…"
STAGE="$WORK/dmg"
mkdir -p "$STAGE"
ditto "$APP" "$STAGE/$APP_NAME"
ln -s /Applications "$STAGE/Applications"
rm -f "$DMG"
# macOS 27 marks `hdiutil create` deprecated, but its replacement (`diskutil image create from`)
# failed with error 156 on macOS 27.3, so hdiutil stays for now. The warning is filtered out.
hdiutil create -volname "Personal AI" -srcfolder "$STAGE" -fs APFS -format UDZO -ov "$DMG" 2>&1 >/dev/null \
  | { grep -v "is deprecated" || true; } >&2

if [ -n "$TEAM_ID" ]; then
  codesign --sign "$IDENTITY" --timestamp "$DMG"
  echo "Notarizing the disk image…"
  xcrun notarytool submit "$DMG" --keychain-profile "$NOTARY_PROFILE" --wait
  xcrun stapler staple "$DMG"
  xcrun stapler validate "$DMG"
  spctl --assess --type open --context context:primary-signature --verbose=2 "$DMG"
  echo "Done: $DMG (signed and notarized)"
else
  hdiutil verify "$DMG" >/dev/null
  echo "Done: $DMG (for this Mac only, not notarized)"
fi
