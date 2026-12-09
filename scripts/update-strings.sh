#!/usr/bin/env bash
# Collects the UI strings of the LocalAgentUI package target into
# App/PersonalAI/Localizable.xcstrings.
#
# Xcode extracts strings only from the app target's own sources, and all UI code lives in the
# package, so run this after adding or changing user-visible text. New strings show up without a
# Swedish translation; translate them in Xcode's String Catalog editor (or the JSON) before
# committing. Strings that are no longer used are marked stale.
#
# Usage: scripts/update-strings.sh
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
DERIVED="$ROOT/.build/xcode-app"
cd "$ROOT"

xcodebuild -project App/PersonalAI.xcodeproj -scheme "Personal AI" \
  -configuration Debug \
  -destination 'platform=macOS,arch=arm64' \
  -derivedDataPath "$DERIVED" \
  -skipMacroValidation -skipPackagePluginValidation \
  ENABLE_DEBUG_DYLIB=NO SWIFT_EMIT_LOC_STRINGS=YES \
  -quiet build

DATA="$DERIVED/Build/Intermediates.noindex/LocalAgent.build/Debug/LocalAgentUI-t.build/Objects-normal/arm64"
args=()
for file in "$DATA"/*.stringsdata; do
  case "$(basename "$file")" in
    # Debug-only preview screens and the scripted demo aren't shipped, so their sample texts aren't translated.
    DebugPreview.stringsdata | DebugDemo.stringsdata | ExtractedAppShortcutsMetadata.stringsdata) ;;
    *) args+=(--stringsdata "$file") ;;
  esac
done
xcrun xcstringstool sync "$ROOT/App/PersonalAI/Localizable.xcstrings" "${args[@]}"

untranslated=$(python3 - "$ROOT/App/PersonalAI/Localizable.xcstrings" <<'EOF'
import json, sys
strings = json.load(open(sys.argv[1]))["strings"]
missing = [key for key, value in strings.items()
           if value.get("extractionState") != "stale"
           and value.get("localizations", {}).get("sv", {}).get("stringUnit", {}).get("state") != "translated"]
print("\n".join(missing))
EOF
)
if [ -n "$untranslated" ]; then
  echo "Strings without a Swedish translation:"
  echo "$untranslated"
else
  echo "All strings are translated."
fi
