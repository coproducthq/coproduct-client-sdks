#!/usr/bin/env bash
# Build the iOS SDK's release coproduct_ffi_uniffiFFI.xcframework: a dynamic
# framework for the device and one universal framework for both simulator
# architectures, each with its own Info.plist, privacy manifest, and dSYM, plus
# the Swift bindings generated against the same Rust source
#
# Every pinned toolchain is asserted rather than recorded, because a release
# built with a different compiler is a different artifact. The build uses a
# fresh CARGO_TARGET_DIR so no cached dependency from another build can ride
# into the framework
#
# Usage: ios-release-xcframework.sh <out-dir>
#   <out-dir>/coproduct_ffi_uniffiFFI.xcframework
#   <out-dir>/bindings/coproduct_ffi_uniffi.swift
set -euo pipefail

OUT_DIR="${1:?usage: $0 <out-dir>}"
[[ -d "$OUT_DIR" ]] || { echo "ERROR: $OUT_DIR is not a directory" >&2; exit 1; }
OUT_DIR="$(cd "$OUT_DIR" && pwd)"

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "$REPO_ROOT"

PINNED_RUST=1.95.0
PINNED_XCODE=26.5
PINNED_IOS_TARGET=15.0

FW=coproduct_ffi_uniffiFFI
CRATE=coproduct-ffi-uniffi
LIB=libcoproduct_ffi_uniffi.dylib
BUNDLE_ID=app.coproduct.ios.ffi
MANIFEST="$REPO_ROOT/sdks/ios/Framework/PrivacyInfo.xcprivacy"
VERSION_FILE="$REPO_ROOT/sdks/ios/Sources/Coproduct/SDKVersion.swift"

fail() { echo "ERROR: $*" >&2; exit 1; }

# --- pinned toolchain assertions -----------------------------------------
actual_rust="$(rustup run "$PINNED_RUST" rustc --version | awk '{print $2}')"
[[ "$actual_rust" == "$PINNED_RUST" ]] || fail "rust $actual_rust, expected $PINNED_RUST"

actual_xcode="$(xcodebuild -version | awk 'NR==1 {print $2}')"
[[ "$actual_xcode" == "$PINNED_XCODE" ]] || fail "Xcode $actual_xcode, expected $PINNED_XCODE"

echo "toolchains: rust $actual_rust, xcode $actual_xcode"

# --- inputs ----------------------------------------------------------------
[[ -f "$MANIFEST" ]] || fail "missing privacy manifest $MANIFEST"

# The bundle version follows the SDK version the release pipeline writes, so
# the framework an app embeds names the release it came from
version="$(sed -n 's/^let coproductSDKVersion = "\([^"]*\)".*/\1/p' "$VERSION_FILE")"
[[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] \
    || fail "coproductSDKVersion in $VERSION_FILE is '$version', expected X.Y.Z"

# --- build -----------------------------------------------------------------
TARGET_DIR="$(mktemp -d "${TMPDIR:-/tmp}/coproduct-ios-release-target.XXXXXX")"
trap 'rm -rf "$TARGET_DIR"' EXIT
export CARGO_TARGET_DIR="$TARGET_DIR"
WORK="$TARGET_DIR/assemble"
mkdir -p "$WORK/bindings" "$WORK/device" "$WORK/simulator" "$WORK/dsyms"

# Debug info is turned on here rather than in the release profile, so the dSYMs
# carry full DWARF while every other release build stays as it is. The shipped
# binaries are stripped after the dSYMs are taken
export IPHONEOS_DEPLOYMENT_TARGET="$PINNED_IOS_TARGET"
export CARGO_PROFILE_RELEASE_DEBUG=true
export CARGO_PROFILE_RELEASE_STRIP=false

# One invocation for all three targets schedules better and builds the
# host-only crates once
echo "building $CRATE for aarch64-apple-ios, aarch64-apple-ios-sim, x86_64-apple-ios"
rustup run "$PINNED_RUST" cargo build --locked --release -p "$CRATE" \
    --target aarch64-apple-ios \
    --target aarch64-apple-ios-sim \
    --target x86_64-apple-ios

DEVICE_LIB="$TARGET_DIR/aarch64-apple-ios/release/$LIB"
SIM_ARM_LIB="$TARGET_DIR/aarch64-apple-ios-sim/release/$LIB"
SIM_X86_LIB="$TARGET_DIR/x86_64-apple-ios/release/$LIB"
for lib in "$DEVICE_LIB" "$SIM_ARM_LIB" "$SIM_X86_LIB"; do
    [[ -f "$lib" ]] || fail "the build produced no $lib"
done

# The binding generator reads the exported interface from a host library built
# from the same source
echo "generating Swift bindings"
rustup run "$PINNED_RUST" cargo build --locked -q -p "$CRATE" --lib
[[ -f "$TARGET_DIR/debug/$LIB" ]] || fail "the host build produced no $LIB"
rustup run "$PINNED_RUST" cargo run --locked -q -p "$CRATE" --features uniffi/cli \
    --bin uniffi-bindgen -- \
    generate --library "$TARGET_DIR/debug/$LIB" --language swift --out-dir "$WORK/bindings"
for generated in coproduct_ffi_uniffi.swift "$FW.h"; do
    [[ -f "$WORK/bindings/$generated" ]] || fail "the binding generator wrote no $generated"
done

# --- frameworks ------------------------------------------------------------
# xcodebuild rejects two frameworks for the same platform, so the simulator
# architectures become one universal binary
lipo -create "$SIM_ARM_LIB" "$SIM_X86_LIB" -output "$WORK/sim.dylib"

# make_framework <dylib> <dir> <supported platform>
make_framework() {
    local dylib="$1" dir="$2" platform="$3"
    local fw="$dir/$FW.framework"
    mkdir -p "$fw/Headers" "$fw/Modules"
    cp "$dylib" "$fw/$FW"
    install_name_tool -id "@rpath/$FW.framework/$FW" "$fw/$FW"
    # The dSYM is taken before strip, and strip -x keeps the LC_UUID, so the
    # two still match for symbolication
    dsymutil "$fw/$FW" -o "$WORK/dsyms/$platform/$FW.framework.dSYM"
    strip -x "$fw/$FW"
    cp "$WORK/bindings/$FW.h" "$fw/Headers/"
    cat > "$fw/Modules/module.modulemap" <<EOF
framework module $FW {
    header "$FW.h"
    export *
}
EOF
    cp "$MANIFEST" "$fw/PrivacyInfo.xcprivacy"
    # XML rather than binary, so the version can be read back as plain text
    cat > "$fw/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleDevelopmentRegion</key><string>en</string>
  <key>CFBundleExecutable</key><string>$FW</string>
  <key>CFBundleIdentifier</key><string>$BUNDLE_ID</string>
  <key>CFBundleInfoDictionaryVersion</key><string>6.0</string>
  <key>CFBundleName</key><string>$FW</string>
  <key>CFBundlePackageType</key><string>FMWK</string>
  <key>CFBundleShortVersionString</key><string>$version</string>
  <key>CFBundleVersion</key><string>$version</string>
  <key>CFBundleSupportedPlatforms</key><array><string>$platform</string></array>
  <key>MinimumOSVersion</key><string>$PINNED_IOS_TARGET</string>
</dict>
</plist>
PLIST
    plutil -lint "$fw/Info.plist" >/dev/null || fail "invalid Info.plist in $fw"
}
make_framework "$DEVICE_LIB" "$WORK/device" iPhoneOS
make_framework "$WORK/sim.dylib" "$WORK/simulator" iPhoneSimulator

XCF="$OUT_DIR/$FW.xcframework"
rm -rf "$XCF" "$OUT_DIR/bindings"
xcodebuild -create-xcframework \
    -framework "$WORK/device/$FW.framework" \
    -debug-symbols "$WORK/dsyms/iPhoneOS/$FW.framework.dSYM" \
    -framework "$WORK/simulator/$FW.framework" \
    -debug-symbols "$WORK/dsyms/iPhoneSimulator/$FW.framework.dSYM" \
    -output "$XCF" >/dev/null

mkdir -p "$OUT_DIR/bindings"
cp "$WORK/bindings/coproduct_ffi_uniffi.swift" "$OUT_DIR/bindings/"

# --- verification ----------------------------------------------------------
# uuids <macho> prints one "arch uuid" line per architecture, sorted
uuids() { dwarfdump --uuid "$1" | awk '{print $3, $2}' | sort; }

# check_dsym_debug_info <slice> <dsym DWARF file> fails unless every
# architecture in the dSYM carries compile units. dsymutil on a binary with no
# debug info still writes a dSYM with matching UUIDs, so the UUID check alone
# passes on one that cannot symbolicate anything
check_dsym_debug_info() {
    local slice="$1" dsym="$2" arch units
    for arch in $(lipo -archs "$dsym"); do
        units="$(dwarfdump --arch "$arch" --debug-info --recurse-depth=0 "$dsym" \
            | grep -c DW_TAG_compile_unit || true)"
        [[ "$units" -gt 0 ]] || fail "$slice dSYM has no DWARF debug info for $arch"
        echo "$slice $arch dSYM has $units compile units"
    done
}

for slice in ios-arm64 ios-arm64_x86_64-simulator; do
    binary="$XCF/$slice/$FW.framework/$FW"
    dsym="$XCF/$slice/dSYMs/$FW.framework.dSYM/Contents/Resources/DWARF/$FW"
    [[ -f "$binary" ]] || fail "missing $slice binary"
    [[ -f "$dsym" ]] || fail "missing $slice dSYM"

    for arch in $(lipo -archs "$binary"); do
        minos="$(vtool -arch "$arch" -show-build "$binary" | awk '$1 == "minos" {print $2; exit}')"
        [[ "$minos" == "$PINNED_IOS_TARGET" ]] \
            || fail "$slice $arch minos is '$minos', expected $PINNED_IOS_TARGET"
        echo "$slice $arch minos $minos"
    done

    binary_uuids="$(uuids "$binary")"
    dsym_uuids="$(uuids "$dsym")"
    [[ -n "$binary_uuids" && "$binary_uuids" == "$dsym_uuids" ]] \
        || fail "$slice dSYM UUIDs do not match the binary: binary [$binary_uuids] dSYM [$dsym_uuids]"
    while IFS= read -r line; do echo "$slice uuid $line matches its dSYM"; done <<< "$binary_uuids"
    check_dsym_debug_info "$slice" "$dsym"
done

echo "built $FW $version into $OUT_DIR"
echo "COPRODUCT_IOS_RELEASE_XCFRAMEWORK_STATUS pass=true"
