#!/usr/bin/env bash
# Generates FlashDrive.xcodeproj from project.yml (the project file is git-ignored).
set -euo pipefail
cd "$(dirname "$0")/.."

if ! command -v xcodegen >/dev/null 2>&1; then
    echo "error: xcodegen not found (expected /opt/homebrew/bin/xcodegen; see docs/design/00-environment.md §3)" >&2
    exit 1
fi

xcodegen generate --spec project.yml --quiet
echo "Generated FlashDrive.xcodeproj"
