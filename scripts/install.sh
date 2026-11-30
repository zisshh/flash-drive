#!/usr/bin/env bash
# Builds FlashDrive.app through scripts/build.sh and copies it to /Applications/FlashDrive.app with ditto, then
# prints the command that starts the installed copy. On macOS 27 a menu bar manager can keep the menu bar items
# of apps that do not run from /Applications withdrawn (reported, docs/research/11-menu-bar-managers.md).
# Usage: scripts/install.sh [Debug|Release]      (default Debug, the build docs/design/02-acceptance.md starts)
# With only the Command Line Tools active (no full Xcode), the Debug app is built by scripts/build-clt.sh instead,
# and a Release install is refused; the script says which build path it used.
# FLASHDRIVE_INSTALL_DIR=<folder> installs into that folder instead of /Applications (used to test this script).
# Move such a test copy away afterwards: macOS registers every copy, so "open FlashDrive" may start that one.
#
# No sudo. It stops, changing nothing, when FlashDrive is running from the destination or the folder can't be
# written. The new copy is put next to the old one and checked first, so a failed install leaves the old app.
set -euo pipefail
cd "$(dirname "$0")/.."

configuration="${1:-Debug}"
case "$configuration" in
    Debug | Release) ;;
    *)
        echo "usage: scripts/install.sh [Debug|Release]" >&2
        exit 64
        ;;
esac

source scripts/toolchain.sh
build_script=scripts/build.sh
build_path="the full Xcode (scripts/build.sh)"
if [[ $clt_only -eq 1 ]]; then
    if [[ "$configuration" != "Debug" ]]; then
        echo "error: a $configuration build needs the full Xcode, and only the Command Line Tools are active." >&2
        echo "Install Xcode, or run scripts/install.sh Debug. Nothing was changed." >&2
        exit 1
    fi
    build_script=scripts/build-clt.sh
    build_path="the Command Line Tools fallback (scripts/build-clt.sh), because no full Xcode is active"
fi
echo "Build path: $build_path."

dest_dir="${FLASHDRIVE_INSTALL_DIR:-/Applications}"
if [[ ! -d "$dest_dir" ]]; then
    echo "error: the destination folder $dest_dir does not exist" >&2
    exit 1
fi
dest_dir="$(cd "$dest_dir" && pwd)"
physical_dir="$(cd "$dest_dir" && pwd -P)"
dest="$dest_dir/FlashDrive.app"
executable="$dest/Contents/MacOS/FlashDrive"

# Every process whose executable lies inside the installed bundle, as "pid path" lines.
running_from_dest() {
    local pid path
    while read -r pid path; do
        case "$path" in
            "$dest"/* | "$physical_dir/FlashDrive.app"/*) echo "$pid $path" ;;
        esac
    done < <(ps -axo pid=,comm=)
    # A copy started with a relative path shows a relative name in ps; lsof finds it by the file itself.
    if [[ -e "$executable" ]] && command -v lsof >/dev/null 2>&1; then
        lsof -t -- "$executable" 2>/dev/null | sed 's/$/ (has the installed executable open)/' || true
    fi
}

refuse_if_running() {
    local found
    found="$(running_from_dest | sort -u -n)"
    if [[ -n "$found" ]]; then
        echo "error: FlashDrive is running from $dest:" >&2
        sed 's/^/  pid /' <<<"$found" >&2
        echo "Quit it first (its menu, then Quit FlashDrive), then run scripts/install.sh again." >&2
        echo "Nothing was changed." >&2
        exit 1
    fi
}

refuse_if_unwritable() {
    if [[ ! -w "$dest_dir" ]] || { [[ -e "$dest" ]] && [[ ! -w "$dest" ]]; }; then
        echo "error: $dest_dir can't be written by $(id -un), and this script does not use sudo." >&2
        echo "Copy the app in Finder instead (Finder asks for an administrator's password), or ask an" >&2
        echo "administrator to make the folder writable. Nothing was changed." >&2
        exit 1
    fi
}

# Checked before the build, so a refusal comes at once, and again just before the copy.
refuse_if_running
refuse_if_unwritable

# Both build scripts print the built app's path on their last line; their other output stays visible on stderr.
app="$("$build_script" "$configuration" | tee /dev/stderr | tail -n 1)"
if [[ ! -d "$app/Contents/MacOS" ]]; then
    echo "error: $build_script did not end with an app bundle path (got: $app)" >&2
    exit 1
fi

refuse_if_running
refuse_if_unwritable

staging="$dest_dir/.FlashDrive.app.installing.$$"
previous="$dest_dir/.FlashDrive.app.previous.$$"
cleanup() {
    # Only ever the two hidden folders this run made itself.
    [[ -e "$staging" ]] && rm -rf -- "$staging"
    [[ -e "$previous" && -e "$dest" ]] && rm -rf -- "$previous"
    return 0
}
trap cleanup EXIT

if ! ditto "$app" "$staging"; then
    echo "error: copying the app into $dest_dir failed. Nothing was changed." >&2
    exit 1
fi
if ! codesign --verify --strict "$staging"; then
    echo "error: the copy's code signature does not verify. Nothing was changed." >&2
    exit 1
fi

# Swap in the new copy whole (copying over the old bundle would leave stale files and break its signature).
if [[ -e "$dest" ]]; then
    mv -- "$dest" "$previous"
fi
if ! mv -- "$staging" "$dest"; then
    [[ -e "$previous" ]] && mv -- "$previous" "$dest"
    echo "error: moving the new copy into place failed; the previous app was put back." >&2
    exit 1
fi

echo "--- installed copy: codesign ---"
codesign -dv "$dest" 2>&1 | grep -E '^(Identifier|Format|Signature|TeamIdentifier)' || true
codesign --verify --strict "$dest"
echo "verify: ok"
echo "Installed $configuration build at $dest"
echo "Build path: $build_path."
echo
echo "Only one FlashDrive runs at a time: quit any other copy (for example one started from build/) first."
quoted_executable="$(printf '%q' "$executable")"
quoted_dest="$(printf '%q' "$dest")"
if [[ "$configuration" == "Debug" ]]; then
    echo "Start the trial (docs/design/02-acceptance.md, Part 1, Step 1.4) from the installed copy:"
    echo
    echo "  FLASHDRIVE_HOME=\"\$HOME/FlashDrive-trial\" $quoted_executable --dev-local-storage"
    echo
    echo "Without FLASHDRIVE_HOME (open $quoted_dest) it uses your real home folder and the Keychain."
else
    echo "Start it like any app, from Finder or with:"
    echo
    echo "  open $quoted_dest"
    echo
    echo "A Release build always uses your real home folder and the login Keychain; it has no trial folder"
    echo "and no --dev-local-storage."
fi
