#!/usr/bin/env bash
# Rebuild the committed CoproductFFI.xcframework from the current Rust FFI
# surface. Run this whenever the UniFFI-exposed surface changes, then commit the
# regenerated bindings and xcframework.
#
# Steps: build the static library for the three iOS triples, build the host
# library the binding generator reads, regenerate the Swift bindings and the C
# header, lipo the two simulator slices into a universal library, and assemble
# the device + simulator xcframework with the fresh header.
#
# COPRODUCT_IOS_SIM_ONLY=1 builds only the arm64 simulator slice, for unit
# tests on an arm64 Mac. It skips the device and x86_64 simulator builds, and
# still runs the host build and regenerates the bindings and the header
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "$ROOT"

GEN_DIR="sdks/ios/Sources/CoproductFFI"
FRAMEWORK="sdks/ios/CoproductFFI.xcframework"
HEADERS_DIR="target/ios-xcframework-headers"
SIM_UNIVERSAL="target/ios-sim-universal/debug"
SIM_ONLY="${COPRODUCT_IOS_SIM_ONLY:-0}"
case "$SIM_ONLY" in
    0 | 1) ;;
    *) echo "COPRODUCT_IOS_SIM_ONLY must be 0 or 1, not $SIM_ONLY" >&2; exit 1 ;;
esac

if [[ "$SIM_ONLY" == 1 ]]; then
    echo "building the static library for the arm64 simulator only"
    cargo build -p coproduct-ffi-uniffi --target aarch64-apple-ios-sim
    SIM_SLICES=(target/aarch64-apple-ios-sim/debug/libcoproduct_ffi_uniffi.a)
    DEVICE_LIBRARY=()
else
    echo "building the static library for the three iOS triples"
    cargo build -p coproduct-ffi-uniffi --target aarch64-apple-ios
    cargo build -p coproduct-ffi-uniffi --target aarch64-apple-ios-sim
    cargo build -p coproduct-ffi-uniffi --target x86_64-apple-ios
    SIM_SLICES=(
        target/aarch64-apple-ios-sim/debug/libcoproduct_ffi_uniffi.a
        target/x86_64-apple-ios/debug/libcoproduct_ffi_uniffi.a
    )
    DEVICE_LIBRARY=(
        -library target/aarch64-apple-ios/debug/libcoproduct_ffi_uniffi.a
        -headers "$HEADERS_DIR"
    )
fi

echo "building the host library the binding generator reads"
cargo build -p coproduct-ffi-uniffi

echo "regenerating swift bindings and the C header"
rm -rf "$GEN_DIR"
mkdir -p "$GEN_DIR"
cargo run -p coproduct-ffi-uniffi --features uniffi/cli --bin uniffi-bindgen -- \
    generate \
    --library target/debug/libcoproduct_ffi_uniffi.dylib \
    --language swift \
    --out-dir "$GEN_DIR"

echo "assembling the xcframework"
rm -rf "$SIM_UNIVERSAL" "$HEADERS_DIR" "$FRAMEWORK"
mkdir -p "$SIM_UNIVERSAL" "$HEADERS_DIR"

lipo -create "${SIM_SLICES[@]}" -output "$SIM_UNIVERSAL/libcoproduct_ffi_uniffi.a"

cp "$GEN_DIR/coproduct_ffi_uniffiFFI.h" "$HEADERS_DIR/"
cp "$GEN_DIR/coproduct_ffi_uniffiFFI.modulemap" "$HEADERS_DIR/module.modulemap"

xcodebuild -create-xcframework \
    ${DEVICE_LIBRARY[@]+"${DEVICE_LIBRARY[@]}"} \
    -library "$SIM_UNIVERSAL/libcoproduct_ffi_uniffi.a" \
    -headers "$HEADERS_DIR" \
    -output "$FRAMEWORK"

echo "COPRODUCT_IOS_XCFRAMEWORK_STATUS pass=true"
