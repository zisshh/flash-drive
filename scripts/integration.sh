#!/usr/bin/env bash
# Integration tests against real rclone, local backend only, no cloud account (01-architecture.md §8.2).
# Usage: scripts/integration.sh [--fuse] [--keychain] [extra swift test args]
#   --fuse      also run tests that need FUSE-T with its extension enabled (FLASHDRIVE_FUSE=1)
#   --keychain  also run tests that write a throwaway item to the login keychain (FLASHDRIVE_KEYCHAIN=1)
# rclone comes from $FLASHDRIVE_RCLONE, else the verified copy in .tools/ (06 §1), else /usr/local/bin/rclone.
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
source "$root/scripts/toolchain.sh"

export FLASHDRIVE_INTEGRATION=1
passthrough=()
for arg in "$@"; do
    case "$arg" in
        --fuse) export FLASHDRIVE_FUSE=1 ;;
        --keychain) export FLASHDRIVE_KEYCHAIN=1 ;;
        *) passthrough+=("$arg") ;;
    esac
done

if [[ -z "${FLASHDRIVE_RCLONE:-}" ]]; then
    for candidate in "$root/.tools/rclone/rclone-v1.76.0-osx-arm64/rclone" /usr/local/bin/rclone; do
        if [[ -x "$candidate" ]]; then
            export FLASHDRIVE_RCLONE="$candidate"
            break
        fi
    done
fi
echo "FLASHDRIVE_RCLONE=${FLASHDRIVE_RCLONE:-<unset: rclone tests will be skipped>}"
echo "FLASHDRIVE_FUSE=${FLASHDRIVE_FUSE:-0} FLASHDRIVE_KEYCHAIN=${FLASHDRIVE_KEYCHAIN:-0}"

cd "$root/FlashDriveCore"
swift test ${clt_swift_test_flags[@]+"${clt_swift_test_flags[@]}"} --filter Integration \
    ${passthrough[@]+"${passthrough[@]}"}
