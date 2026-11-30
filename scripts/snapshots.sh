#!/usr/bin/env bash
# Builds FlashDrive.app and renders every view with each of its fixture view models to PNG files
# (light and dark, 2x) in build/snapshots, using the app's snapshot mode. No window or menu-bar item is shown.
# Usage: scripts/snapshots.sh [output-folder]      (default build/snapshots)
set -euo pipefail
cd "$(dirname "$0")/.."

out="${1:-build/snapshots}"
app=$(scripts/build.sh | tail -n 1)
binary="$app/Contents/MacOS/FlashDrive"
if [[ ! -x "$binary" ]]; then
    echo "error: $binary is missing" >&2
    exit 1
fi

mkdir -p "$out"
"$binary" --render-snapshots "$out"
echo "--- $(find "$out" -name '*.png' | wc -l | tr -d ' ') PNG files in $out ---"
