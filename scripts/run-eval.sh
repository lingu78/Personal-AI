#!/usr/bin/env bash
# Builds localagent-eval with xcodebuild (plain `swift build` cannot compile MLX's Metal shaders)
# and runs it. All arguments go to localagent-eval, for example:
#   scripts/run-eval.sh --mock
#   scripts/run-eval.sh --model mlx-community/gemma-4-26b-a4b-it-4bit
#   scripts/run-eval.sh --model lmstudio-community/Qwen3.6-35B-A3B-MLX-4bit --tasks 1,2,9
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
DERIVED="$ROOT/.build/xcode"
CONFIG="${EVAL_CONFIG:-Release}"

cd "$ROOT"
mkdir -p "$ROOT/.build"
xcodebuild -scheme localagent-eval -configuration "$CONFIG" \
  -destination 'platform=macOS,arch=arm64' \
  -derivedDataPath "$DERIVED" \
  -skipMacroValidation -skipPackagePluginValidation \
  build >"$ROOT/.build/eval-build.log" 2>&1 || {
    echo "Build failed; see .build/eval-build.log" >&2
    tail -40 "$ROOT/.build/eval-build.log" >&2
    exit 1
  }

# Resource bundles (MLX's Metal library, the model catalog) sit next to the binary.
exec "$DERIVED/Build/Products/$CONFIG/localagent-eval" "$@"
