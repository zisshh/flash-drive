#!/usr/bin/env bash
# Read-performance harness for the built-in mode (route a, rclone nfsmount) against a stand-in
# remote with a cloud-like first-byte delay. No cloud account, nothing installed, no sudo.
#
# Usage: scripts/readperf.sh [candidate ...] [--check] [--list] [--play] [--delay S] [--rate 8M]
#                            [--settle S] [--seq-budget S] [--workdir DIR] [--show-requests]
#                            [--eight] [--eight-at-once N] [--debug] [--keep-data]
#   With no candidate it runs "shipped": route a's argv from the golden file
#   (FlashDriveCore/Tests/FlashDriveCoreTests/Fixtures/argv/a.golden.txt) with only the remote,
#   the paths and the ports replaced. "before-12" is route a before research 12,
#   "before-readahead" route a before its 2 MiB read-ahead; "all" runs every candidate; --list
#   names them. --play adds a full-playback step.
#   --check runs "shipped" (or the one candidate named, e.g. --check before-readahead) and exits
#   non-zero unless, on the delayed stand-in, the small file
#   opens within 3 first-byte delays, each jump costs at most 3 delays and starts at most 2
#   origin requests, 20 MiB in order run above 2 MiB/s, and the cache is back near zero within
#   90 s of closing. It also runs --eight and prints its figures without failing on them
#   (about 3-4 minutes in all).
#   --eight, after the cache has been given back: the first and last 2 MiB of 12 files in one
#   folder, 8 files at a time (a Finder folder of videos in icon view), with a small file read
#   meanwhile; one wait per jump holds for one file at a time only (research 12, section 6).
#   --eight-at-once 1 gives the one-at-a-time cost to compare with. --check prints the step's
#   targets (no file slower than 3 x its one-at-a-time cost, the preview within 3 delays) as
#   INFO; run.py's EIGHT_FAILS_CHECK makes them fail --check once a threshold is agreed.
#   --debug runs any candidate with rclone's log at DEBUG, kept in one file.
#   At the end the stand-in files (origin-data/) and each run's cache/ are removed, so nothing
#   but the small logs and results is left; --keep-data keeps them.
#   Each candidate takes about 1-5 minutes, including a 60 s wait to see the cache given back;
#   the 20 MiB step stops after --seq-budget seconds (default 60) when reads are that slow.
#
# What it does (scripts/readperf/): origin.py serves a 200 KiB and a 300 MiB file on 127.0.0.1
# with a 1.2 s delay before every first byte and 8 MB/s per request, logging every request;
# rclone's http backend reads it; run.py mounts it with nfsmount inside the work folder;
# access.py reads like a Finder preview and prints seconds, origin requests and bytes per step,
# and the cache folder's peak and its size after the wait. Every mount is undone at the end.
#
# rclone comes from $FLASHDRIVE_RCLONE, else the verified copy in .tools/ of this checkout or of
# the main checkout (06 §1). The work folder defaults to $TMPDIR/flashdrive-readperf.
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"

rclone="${FLASHDRIVE_RCLONE:-}"
if [[ -z "$rclone" ]]; then
    common="$(cd "$root" && cd "$(git rev-parse --git-common-dir 2>/dev/null)/.." 2>/dev/null && pwd || true)"
    for candidate in "$root/.tools/rclone/rclone-v1.76.0-osx-arm64/rclone" \
                     "$common/.tools/rclone/rclone-v1.76.0-osx-arm64/rclone"; do
        if [[ -x "$candidate" ]]; then
            rclone="$candidate"
            break
        fi
    done
fi
if [[ -z "$rclone" ]]; then
    echo "readperf: no rclone; set FLASHDRIVE_RCLONE or run scripts/bootstrap.sh" >&2
    exit 2
fi

workdir="${TMPDIR:-/tmp}"
workdir="${workdir%/}/flashdrive-readperf"
passthrough=()
while [[ $# -gt 0 ]]; do
    case "$1" in
        --workdir) workdir="$2"; shift 2 ;;
        *) passthrough+=("$1"); shift ;;
    esac
done
mkdir -p "$workdir"

export PYTHONDONTWRITEBYTECODE=1
exec python3 "$root/scripts/readperf/run.py" --repo "$root" --rclone "$rclone" \
    --workdir "$workdir" ${passthrough[@]+"${passthrough[@]}"}
