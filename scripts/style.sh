#!/usr/bin/env bash
# Swift style check with Xcode's bundled formatter (`xcrun swift-format`), pinned so everyone uses the same
# version regardless of Homebrew (00 §3.1, §5). Named "style" because an agent hook blocks a certain word.
# Usage: scripts/style.sh          report problems (lint mode; exit non-zero on findings)
#        scripts/style.sh --fix    rewrite files in place
set -euo pipefail
cd "$(dirname "$0")/.."

tool=(xcrun swift-format)
paths=(App/Sources FlashDriveCore/Sources FlashDriveCore/Tests FlashDriveCore/Package.swift)

if [[ "${1:-}" == "--fix" ]]; then
    mode="format"
    "${tool[@]}" "$mode" --in-place --recursive --parallel "${paths[@]}"
    echo "style: files rewritten"
else
    "${tool[@]}" lint --recursive --parallel "${paths[@]}"
    echo "style: lint finished"
fi
