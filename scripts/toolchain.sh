# Sourced by scripts/test.sh, integration.sh, lint.sh and install.sh: which developer tools are active.
# With a full Xcode active it changes nothing. With only the Command Line Tools active (`xcode-select -p` ends in
# CommandLineTools) it sets what they need:
#   clt_only=1
#   clt_swift_test_flags  extra `swift test` arguments: swift-testing's framework folder, its macro plugin and an
#                         rpath to it, and cross-import overlays off (the tools' _Testing_Foundation has no modules)
#   TOOLCHAIN_DIR         exported for swiftlint, which otherwise looks for Xcode's sourcekitd and crashes
# shellcheck shell=bash
developer_dir="$(xcode-select -p 2>/dev/null || true)"
clt_only=0
clt_swift_test_flags=()
if [[ "$developer_dir" == */CommandLineTools ]]; then
    clt_only=1
    clt_frameworks="$developer_dir/Library/Developer/Frameworks"
    clt_swift_test_flags=(
        -Xswiftc -F -Xswiftc "$clt_frameworks"
        -Xswiftc -plugin-path -Xswiftc "$developer_dir/usr/lib/swift/host/plugins/testing"
        -Xswiftc -Xfrontend -Xswiftc -disable-cross-import-overlays
        -Xlinker -rpath -Xlinker "$clt_frameworks"
    )
    export TOOLCHAIN_DIR="${TOOLCHAIN_DIR:-$developer_dir}"
    echo "note: only the Command Line Tools are active ($developer_dir), not a full Xcode; using their settings" \
        "from scripts/toolchain.sh" >&2
fi
