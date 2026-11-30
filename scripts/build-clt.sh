#!/usr/bin/env bash
# Fallback build of FlashDrive.app with only the Command Line Tools, for when the full Xcode is absent.
# The normal build is scripts/build.sh (xcodegen + xcodebuild); this one does by hand what it does:
#   1. builds FlashDriveCore with SwiftPM,
#   2. compiles and links the app sources with swiftc (Swift 6 language mode, complete concurrency checking,
#      warnings are errors; NO_PREVIEW_MACROS, because the tools have no #Preview macro plugin),
#   3. assembles FlashDrive.app with the Info.plist keys Xcode generates from project.yml,
#   4. signs it ad hoc with no entitlements (as project.yml asks) and verifies the signature.
# Debug (the default): DEBUG defined, -Onone -g, into build/clt/Debug/FlashDrive.app (scripts/install.sh uses it).
# Release: no DEBUG, -O with whole-module optimisation, no debug info, source paths mapped to "." and the
# executable stripped, so the bundle names no folder of the Mac that built it; into build/clt/Release/FlashDrive.app.
# scripts/package-dmg.sh builds Release and checks that the bundle holds no such path.
# What it cannot do: compiling an asset catalog (actool is Xcode's; the catalog holds only an empty accent color,
# which Xcode compiles to nothing either), Xcode previews.
# Output goes to build/clt/, never into build/DerivedData. The built app's path is printed on the last line.
# Usage: scripts/build-clt.sh [Debug|Release]
#        FLASHDRIVE_CONFIGURATION=Release scripts/build-clt.sh      (an argument wins over the variable)
set -euo pipefail
cd "$(dirname "$0")/.."

configuration="${1:-${FLASHDRIVE_CONFIGURATION:-Debug}}"
root="$(pwd -P)"
case "$configuration" in
    Debug)
        spm_configuration=debug
        objects_dir=obj
        swiftc_mode=(-D DEBUG -Onone -g)
        ;;
    Release)
        spm_configuration=release
        objects_dir=obj-release
        # Prefix maps turn this checkout's path into "." wherever the compiler writes a source path (#filePath,
        # debug info, coverage); without -g and after strip no object-file or module path is left either.
        prefix_maps=(-file-prefix-map "$root=." -debug-prefix-map "$root=." -coverage-prefix-map "$root=.")
        swiftc_mode=(-O -whole-module-optimization "${prefix_maps[@]}")
        ;;
    *)
        echo "usage: scripts/build-clt.sh [Debug|Release]  (or FLASHDRIVE_CONFIGURATION=Debug|Release)" >&2
        echo "Nothing was built." >&2
        exit 64
        ;;
esac

out="build/clt"
spm="$out/spm"
objects="$out/$objects_dir"
app="$out/$configuration/FlashDrive.app"
target="arm64-apple-macos26.0"
sdk="$(xcrun --show-sdk-path)"

# One setting from project.yml's FlashDrive target, e.g. setting MARKETING_VERSION -> 0.1.0.
setting() {
    local value
    value="$(sed -n "s/^ *$1: *\"\{0,1\}\([^\"]*\)\"\{0,1\} *$/\1/p" project.yml | tail -n 1)"
    if [[ -z "$value" ]]; then
        echo "error: $1 not found in project.yml" >&2
        exit 1
    fi
    printf '%s' "$value"
}
bundle_id="$(setting PRODUCT_BUNDLE_IDENTIFIER)"
product="$(setting PRODUCT_NAME)"
display_name="$(setting INFOPLIST_KEY_CFBundleDisplayName)"
category="$(setting INFOPLIST_KEY_LSApplicationCategoryType)"
version="$(setting MARKETING_VERSION)"
build_number="$(setting CURRENT_PROJECT_VERSION)"
minimum="$(setting MACOSX_DEPLOYMENT_TARGET)"

echo "== toolchain: $(xcode-select -p); $(swiftc --version 2>&1 | head -n 1)"
echo "== SDK: macOS $(xcrun --show-sdk-version) ($(xcrun --show-sdk-build-version))"

echo "== FlashDriveCore (SwiftPM, $spm_configuration)"
spm_extra=()
if [[ "$configuration" == "Release" ]]; then
    for flag in "${prefix_maps[@]}"; do spm_extra+=(-Xswiftc "$flag"); done
fi
swift build --package-path FlashDriveCore --scratch-path "$spm" -c "$spm_configuration" --target FlashDriveCore \
    -Xswiftc -warnings-as-errors ${spm_extra[@]+"${spm_extra[@]}"}
bin="$spm/arm64-apple-macosx/$spm_configuration"
core_objects=()
while IFS= read -r object; do core_objects+=("$object"); done \
    < <(find "$bin/FlashDriveCore.build" -name '*.o' | sort)
if [[ ${#core_objects[@]} -eq 0 ]]; then
    echo "error: no FlashDriveCore object files in $bin/FlashDriveCore.build" >&2
    exit 1
fi

echo "== FlashDrive (swiftc, $configuration)"
sources=()
while IFS= read -r source; do sources+=("$source"); done < <(find App/Sources -name '*.swift' | sort)
mkdir -p "$objects"
swiftc -emit-executable -o "$objects/$product" \
    -module-name "$product" -parse-as-library \
    -swift-version 6 -strict-concurrency=complete -warnings-as-errors \
    "${swiftc_mode[@]}" -D NO_PREVIEW_MACROS \
    -target "$target" -sdk "$sdk" \
    -I "$bin/Modules" \
    "${sources[@]}" "${core_objects[@]}"

echo "== assemble $app"
case "$app" in
    build/clt/*) [[ -e "$app" ]] && rm -rf -- "$app" ;;
    *) echo "error: refusing to replace $app outside build/clt" >&2; exit 1 ;;
esac
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
cp "$objects/$product" "$app/Contents/MacOS/$product"
if [[ "$configuration" == "Release" ]]; then
    # Drops the symbol table with its debug-map entries (the object files' absolute paths). The linker's ad-hoc
    # signature this invalidates is replaced by codesign below.
    strip -no_code_signature_warning "$app/Contents/MacOS/$product"
fi
printf 'APPL????' > "$app/Contents/PkgInfo"

# The keys Xcode's GENERATE_INFOPLIST_FILE writes for this target (compared with an Xcode-built copy), minus
# DTXcode, DTXcodeBuild and DTCompiler, which name an Xcode this build did not use.
plist="$app/Contents/Info.plist"
cat > "$plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>BuildMachineOSBuild</key>
	<string>$(sw_vers -buildVersion)</string>
	<key>CFBundleDevelopmentRegion</key>
	<string>en</string>
	<key>CFBundleDisplayName</key>
	<string>$display_name</string>
	<key>CFBundleExecutable</key>
	<string>$product</string>
	<key>CFBundleIdentifier</key>
	<string>$bundle_id</string>
	<key>CFBundleInfoDictionaryVersion</key>
	<string>6.0</string>
	<key>CFBundleName</key>
	<string>$product</string>
	<key>CFBundlePackageType</key>
	<string>APPL</string>
	<key>CFBundleShortVersionString</key>
	<string>$version</string>
	<key>CFBundleSupportedPlatforms</key>
	<array>
		<string>MacOSX</string>
	</array>
	<key>CFBundleVersion</key>
	<string>$build_number</string>
	<key>DTPlatformBuild</key>
	<string>$(xcrun --show-sdk-build-version)</string>
	<key>DTPlatformName</key>
	<string>macosx</string>
	<key>DTPlatformVersion</key>
	<string>$(xcrun --show-sdk-version)</string>
	<key>DTSDKBuild</key>
	<string>$(xcrun --show-sdk-build-version)</string>
	<key>DTSDKName</key>
	<string>macosx$(xcrun --show-sdk-version)</string>
	<key>LSApplicationCategoryType</key>
	<string>$category</string>
	<key>LSMinimumSystemVersion</key>
	<string>$minimum</string>
	<key>LSUIElement</key>
	<true/>
</dict>
</plist>
PLIST
plutil -lint "$plist"

echo "== codesign (ad hoc, no entitlements)"
codesign --force --sign - --timestamp=none "$app"

echo "--- codesign summary ---"
codesign -dv "$app" 2>&1 | grep -E '^(Identifier|Format|Signature|TeamIdentifier|Runtime)' || true
codesign --verify --strict "$app"
echo "verify: ok"
echo "$app"
