#!/usr/bin/env bash
# SwiftLint over App/ and FlashDriveCore/ with the repo's .swiftlint.yml. Warnings fail the run (--strict).
# First, the checks of scripts/render-guide.py (the guide inside the disk image), which also render this README:
# a README change the renderer cannot turn into a faithful page fails here, before a disk image is made.
set -euo pipefail
cd "$(dirname "$0")/.."
source scripts/toolchain.sh

python3 -B scripts/test_render_guide.py
echo "render-guide: checks passed"

if ! command -v swiftlint >/dev/null 2>&1; then
    echo "error: swiftlint not found (expected /opt/homebrew/bin/swiftlint; see docs/design/00-environment.md §3)" >&2
    exit 1
fi

swiftlint lint --config .swiftlint.yml --strict --quiet "$@"
echo "swiftlint: no violations"
