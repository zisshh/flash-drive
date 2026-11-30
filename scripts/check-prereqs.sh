#!/usr/bin/env bash
# Read-only report of what FlashDrive needs on this Mac: rclone (path, version, go/tags, quarantine),
# FUSE-T / macFUSE files, and the FSKit module list from pluginkit. Changes nothing; always exits 0.
# rclone is run with --config/--cache-dir in a throwaway folder so ~/.config/rclone is never created (06 §6 item 1).
set -euo pipefail

say() { printf '%-28s %s\n' "$1" "$2"; }

scratch="$(mktemp -d "${TMPDIR:-/tmp}/flashdrive-prereqs.XXXXXX")"
trap 'rm -rf "$scratch"' EXIT

echo "== rclone =="
found=0
for candidate in /usr/local/bin/rclone "$HOME/bin/rclone" "$HOME/.local/bin/rclone" /opt/homebrew/bin/rclone; do
    if [[ -x "$candidate" ]]; then
        found=1
        say "found" "$candidate"
        if xattr -p com.apple.quarantine "$candidate" >/dev/null 2>&1; then
            say "  quarantine" "PRESENT (fix: xattr -d com.apple.quarantine $candidate)"
        else
            say "  quarantine" "none"
        fi
        if output="$("$candidate" version --config "$scratch/probe.conf" --cache-dir "$scratch/cache" 2>&1)"; then
            say "  version" "$(printf '%s\n' "$output" | head -n 1)"
            say "  go/tags" "$(printf '%s\n' "$output" | sed -n 's/^- go\/tags: *//p')"
        else
            say "  version" "FAILED to run: $(printf '%s\n' "$output" | head -n 1)"
        fi
        [[ "$candidate" == /opt/homebrew/* ]] && say "  note" "Homebrew build: its mount command is disabled; use the official build"
    fi
done
[[ $found -eq 0 ]] && say "found" "none (install the official build: https://rclone.org/downloads/)"

echo
echo "== FUSE runtimes =="
for file in /usr/local/lib/libfuse-t.dylib "/Library/Application Support/fuse-t" \
            /usr/local/lib/libfuse.2.dylib /Library/Filesystems/macfuse.fs; do
    if [[ -e "$file" ]]; then say "present" "$file"; else say "missing" "$file"; fi
done

echo
echo "== FSKit modules (pluginkit; '+' = enabled, '-' = disabled) =="
if command -v pluginkit >/dev/null 2>&1; then
    pluginkit -m -v -p com.apple.fskit.fsmodule 2>&1 | grep -iE 'fuse|macfuse' || echo "(no FUSE-T or macFUSE module listed)"
else
    echo "(pluginkit not available)"
fi
exit 0
