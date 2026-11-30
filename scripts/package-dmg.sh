#!/usr/bin/env bash
# Builds the Release FlashDrive.app with the Command Line Tools (scripts/build-clt.sh Release) and packs it into a
# disk image, so that a person can install FlashDrive without cloning the repository:
#   build/dist/FlashDrive-<version>.dmg          compressed (UDZO), read-only, volume name FlashDrive; it holds
#                                                FlashDrive.app, a link to /Applications to drag it onto, and
#                                                the install and setup guide as "Read Me First.html"
#   build/dist/FlashDrive-<version>.dmg.sha256   its SHA-256 as `shasum -a 256` prints it (check: shasum -a 256 -c)
#   build/dist/FlashDrive-<version>-guide.html   the same guide, byte for byte, to publish beside the image
# The version is CFBundleShortVersionString of the built app (MARKETING_VERSION in project.yml).
# The guide is rendered from README.md by scripts/render-guide.py (the title and the sections from "What you
# need" to "Remove"), so that a person who has only the image, and cannot open the repository, can set up.
# It is rendered first, before the Release build, so that a README the renderer cannot handle, or one that names
# another version, stops the script in seconds.
#
# Signing: ad hoc with no entitlements, as scripts/build-clt.sh signs every build. This Mac has no Developer ID
# certificate, so the app is NOT notarised: Gatekeeper refuses it at the first open after a download, and the
# person has to allow it once (docs/RELEASING.md says how, and what notarising would need).
# rclone is NOT bundled: the app looks for it where it always does, and its checklist says how to install it.
#
# Checks, each of which stops the script with an error:
#   - the bundle's signature verifies (codesign --verify --deep --strict) and its executable is arm64 only;
#   - no file in the bundle contains "/Users/", the builder's home folder or the builder's user name (id -un);
#   - no rclone inside the bundle;
#   - scripts/render-guide.py renders the guide. It stops on Markdown it does not handle, and when the README's
#     guide does not name "FlashDrive-<version>.dmg" or does not say "version <version>". The guide must not
#     contain "/Users/", the home folder or the user name either;
#   - the built app's version is the one the guide was rendered for (MARKETING_VERSION in project.yml);
#   - the finished image verifies (hdiutil verify), and attached read-only it holds exactly FlashDrive.app,
#     Applications -> /Applications and Read Me First.html; the app on it passes the bundle checks above again,
#     and the guide on it is the same, byte for byte, as the one rendered, and passes the same path check.
# The image is attached with -nobrowse at a folder inside build/dist and always detached before the script exits.
# build/ is ignored by git: never commit the image. Running again replaces the image, its checksum and the guide.
# Usage: scripts/package-dmg.sh
set -euo pipefail
cd "$(dirname "$0")/.."

dist="build/dist"
volume="FlashDrive"
user="$(id -un)"
mkdir -p "$dist"
stage="$dist/.stage.$$"
mount_point="$dist/.check.$$"
guide_partial="$dist/.guide.$$.html"
guide_name="Read Me First.html"
attached=0

cleanup() {
    if [[ $attached -eq 1 ]]; then
        hdiutil detach "$mount_point" -quiet || hdiutil detach "$mount_point" -force -quiet || true
    fi
    # Only ever the folders and the file this run made itself, inside build/dist.
    [[ -d "$stage" ]] && rm -rf -- "$stage"
    [[ -d "$mount_point" ]] && rmdir -- "$mount_point" 2>/dev/null
    [[ -f "$guide_partial" ]] && rm -f -- "$guide_partial"
    # render-guide.py writes "<output>.partial" and renames it; a run stopped mid-write leaves it behind.
    [[ -f "$guide_partial.partial" ]] && rm -f -- "$guide_partial.partial"
    return 0
}
trap cleanup EXIT

fail() {
    echo "error: $*" >&2
    exit 1
}

# Stops if a file, or any file in a folder, contains "/Users/", the builder's home folder or the user name.
check_no_local_paths() {
    local path="$1" advice="$2" found
    found="$(grep -r -l -a -F -e '/Users/' -e "$HOME" -e "$user" "$path" || true)"
    if [[ -n "$found" ]]; then
        echo "error: these files in $path contain '/Users/', the home folder or the user name '$user':" >&2
        sed 's/^/  /' <<<"$found" >&2
        echo "$advice" >&2
        exit 1
    fi
}

# The checks on an app bundle, run on the built app and again on the copy inside the attached image.
check_bundle() {
    local app="$1" executable found
    executable="$app/Contents/MacOS/FlashDrive"
    [[ -x "$executable" ]] || fail "$executable is missing"
    codesign --verify --deep --strict "$app" || fail "the signature of $app does not verify"
    [[ "$(lipo -archs "$executable")" == "arm64" ]] || fail "$executable is not arm64 only: $(lipo -archs "$executable")"
    found="$(find "$app" -iname '*rclone*' -print)"
    [[ -z "$found" ]] || fail "rclone must not be bundled, but $app holds: $found"
    check_no_local_paths "$app" "Every such path must be mapped away (see the Release flags in scripts/build-clt.sh)."
    echo "checked: $app (signature, arm64, no rclone, no local paths)"
}

# The check on the guide, run on the rendered page and again on the copy inside the attached image.
check_guide() {
    local guide="$1"
    [[ -f "$guide" && -s "$guide" ]] || fail "$guide is missing or empty"
    check_no_local_paths "$guide" "The guide is rendered from README.md: take the path or the name out of the README."
    echo "checked: $guide (no local paths)"
}

# MARKETING_VERSION from project.yml, as scripts/build-clt.sh reads it into the app's CFBundleShortVersionString.
version="$(sed -n 's/^ *MARKETING_VERSION: *"\{0,1\}\([^"]*\)"\{0,1\} *$/\1/p' project.yml | tail -n 1)"
[[ "$version" =~ ^[0-9]+(\.[0-9]+)*$ ]] || fail "unexpected MARKETING_VERSION '$version' in project.yml"

echo "== guide (scripts/render-guide.py --version $version), before the build"
python3 -B scripts/render-guide.py --version "$version" --output "$guide_partial" \
    || fail "scripts/render-guide.py could not render the guide from README.md"
check_guide "$guide_partial"

echo "== Release build (scripts/build-clt.sh Release)"
# build-clt.sh prints the app's path on its last line; its other output stays visible on stderr.
app="$(scripts/build-clt.sh Release | tee /dev/stderr | tail -n 1)"
[[ "$app" == build/clt/Release/FlashDrive.app ]] || fail "scripts/build-clt.sh Release ended with '$app'"
check_bundle "$app"

plist="$app/Contents/Info.plist"
app_version="$(plutil -extract CFBundleShortVersionString raw "$plist")"
build_number="$(plutil -extract CFBundleVersion raw "$plist")"
minimum="$(plutil -extract LSMinimumSystemVersion raw "$plist")"
[[ "$app_version" == "$version" ]] \
    || fail "the app's version is '$app_version' in $plist, but the guide was rendered for $version (project.yml)"
name="FlashDrive-$version.dmg"
dmg="$dist/$name"
partial="$dist/.FlashDrive-$version.partial.dmg"
guide="$dist/FlashDrive-$version-guide.html"

echo "== stage $name"
mkdir "$stage"
ditto "$app" "$stage/FlashDrive.app"
ln -s /Applications "$stage/Applications"
cp -- "$guide_partial" "$stage/$guide_name"

echo "== hdiutil create (UDZO, read-only, volume $volume)"
[[ -e "$partial" ]] && rm -f -- "$partial"
hdiutil create -quiet -volname "$volume" -srcfolder "$stage" -fs HFS+ -format UDZO -ov "$partial"
hdiutil verify -quiet "$partial" || fail "hdiutil verify failed on $partial"

echo "== check the image attached read-only"
mkdir "$mount_point"
hdiutil attach -quiet -readonly -nobrowse -noautoopen -mountpoint "$mount_point" "$partial"
attached=1
entries="$(cd "$mount_point" && find . -mindepth 1 -maxdepth 1 ! -name '.fseventsd' ! -name '.Trashes' | sort | tr '\n' ' ')"
[[ "$entries" == "./Applications ./FlashDrive.app ./$guide_name " ]] \
    || fail "the image holds '$entries', not FlashDrive.app, Applications and $guide_name"
[[ -L "$mount_point/Applications" && "$(readlink "$mount_point/Applications")" == /Applications ]] \
    || fail "Applications on the image is not a link to /Applications"
check_bundle "$mount_point/FlashDrive.app"
[[ -f "$mount_point/$guide_name" && ! -L "$mount_point/$guide_name" ]] || fail "$guide_name on the image is not a file"
cmp -s "$mount_point/$guide_name" "$guide_partial" || fail "$guide_name on the image differs from the rendered guide"
check_guide "$mount_point/$guide_name"
hdiutil detach "$mount_point" -quiet
attached=0
rmdir -- "$mount_point"

mv -f -- "$partial" "$dmg"
mv -f -- "$guide_partial" "$guide"
(cd "$dist" && shasum -a 256 "$name" > "$name.sha256" && shasum -a 256 -c "$name.sha256" >/dev/null) \
    || fail "the checksum of $dmg does not check"

echo "--- $dmg ---"
echo "version $version (build $build_number), minimum macOS $minimum, $(lipo -archs "$app/Contents/MacOS/FlashDrive")"
echo "app bundle: $(du -sk "$app" | cut -f 1) KiB; image: $(stat -f %z "$dmg") bytes"
echo "sha256: $(cut -d ' ' -f 1 "$dmg.sha256")"
echo "guide: $guide, $(stat -f %z "$guide") bytes, sha256 $(shasum -a 256 "$guide" | cut -d ' ' -f 1)"
echo "Signed ad hoc and not notarised: see docs/RELEASING.md for what a person sees at the first open."
echo "$dmg"
