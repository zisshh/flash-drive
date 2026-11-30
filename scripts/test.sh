#!/usr/bin/env bash
# Unit tests for FlashDriveCore: no network, no rclone, no FUSE (01-architecture.md §8.1).
# Extra arguments go to `swift test`, e.g. scripts/test.sh --filter Redactor
#
# The run also fails if it leaves a new `flashdrive-` entry in the per-user temporary folder: every test that
# needs the real disk must clean up after itself (Tests/FlashDriveCoreTests/ScratchFolder.swift).
set -euo pipefail
source "$(dirname "$0")/toolchain.sh"
cd "$(dirname "$0")/../FlashDriveCore"

# The folder FileManager.default.temporaryDirectory gives the test process.
temp="$(getconf DARWIN_USER_TEMP_DIR)"
scratch_entries() { find "$temp" -mindepth 1 -maxdepth 1 -name 'flashdrive-*' -print 2>/dev/null | sort; }
before="$(scratch_entries)"

status=0
swift test ${clt_swift_test_flags[@]+"${clt_swift_test_flags[@]}"} "$@" || status=$?

# Entries another run is still using right now go away by themselves; give them up to 10 s.
left=""
for _ in 1 2 3 4 5 6 7 8 9 10 11; do
    left="$(comm -13 <(printf '%s\n' "$before") <(scratch_entries) | sed '/^$/d')"
    [[ -z "$left" ]] && break
    sleep 1
done
if [[ -n "$left" ]]; then
    echo "error: this test run left new 'flashdrive-' entries in $temp ($(printf '%s\n' "$left" | wc -l | tr -d ' ')):" >&2
    printf '%s\n' "$left" | sed 's/^/  /' >&2
    echo "Every test that makes a file or folder on the real disk must take it away again, pass or fail:" >&2
    echo "use withScratchFolder (Tests/FlashDriveCoreTests/ScratchFolder.swift). A test run going on in" >&2
    echo "another checkout at the same time can also cause this; run again once it has finished." >&2
    [[ $status -eq 0 ]] && status=1
fi
exit $status
