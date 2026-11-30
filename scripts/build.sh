#!/usr/bin/env bash
# Builds FlashDrive.app (ad-hoc signed) into build/DerivedData and prints a codesign summary.
# Usage: scripts/build.sh [Debug|Release]      (default Debug)
# The built app's path is printed on the last line.
set -euo pipefail
cd "$(dirname "$0")/.."

configuration="${1:-Debug}"
derived="build/DerivedData"
app="$derived/Build/Products/$configuration/FlashDrive.app"

scripts/bootstrap.sh

beautify=(cat)
if command -v xcbeautify >/dev/null 2>&1; then
    beautify=(xcbeautify --quiet)
fi

xcodebuild \
    -project FlashDrive.xcodeproj \
    -scheme FlashDrive \
    -configuration "$configuration" \
    -destination "platform=macOS" \
    -derivedDataPath "$derived" \
    CODE_SIGN_IDENTITY=- \
    CODE_SIGN_STYLE=Manual \
    DEVELOPMENT_TEAM= \
    build 2>&1 | "${beautify[@]}"

if [[ ! -d "$app" ]]; then
    echo "error: build finished but $app is missing" >&2
    exit 1
fi

echo "--- codesign summary ---"
codesign -dv "$app" 2>&1 | grep -E '^(Identifier|Format|Signature|TeamIdentifier|Runtime)' || true
codesign --verify --strict "$app"
echo "verify: ok"
echo "$app"
