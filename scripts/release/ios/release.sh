#!/usr/bin/env bash
# Build, audit, stage, and gate one iOS release, stopping at the first
# failure. PR checks and the publish workflow both run this, so a release is
# published only from a tree that passed exactly what every PR passes
#
# Usage: release.sh <out-dir>
#   <out-dir> must not exist yet, or be empty. It receives
#   <out-dir>/xcframework/  what ios-release-xcframework.sh builds
#   <out-dir>/stage/        what stage-mirror.sh stages, the mirror tree and
#                           the release asset among it
#
# Environment:
#   COPRODUCT_IOS_SIM_UDID  a booted simulator, from boot-sim.sh
#   COPRODUCT_IOS_VERSION   the version being released, X.Y.Z. Release mode
#                           passes the tag's version, which must equal the one
#                           in SDKVersion.swift. Unset, that one is used
set -euo pipefail

OUT="${1:?usage: $0 <out-dir>}"
: "${COPRODUCT_IOS_SIM_UDID:?must be the UDID of a booted simulator, from boot-sim.sh}"

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)"
VERSION_FILE="$REPO_ROOT/sdks/ios/Sources/Coproduct/SDKVersion.swift"

fail() { echo "ERROR: $*" >&2; exit 1; }

trap 'echo "release time: ${SECONDS}s"' EXIT
step_started=$SECONDS
step() {
    if [[ -n "${STEP:-}" ]]; then echo "step $STEP took $((SECONDS - step_started))s"; fi
    STEP="$1"
    step_started=$SECONDS
    echo
    echo "=== $STEP ==="
}

source_version="$(sed -n 's/^let coproductSDKVersion = "\([^"]*\)".*/\1/p' "$VERSION_FILE")"
[[ "$source_version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] \
    || fail "coproductSDKVersion in $VERSION_FILE is '$source_version', expected X.Y.Z"
VERSION="${COPRODUCT_IOS_VERSION:-$source_version}"
[[ "$VERSION" == "$source_version" ]] \
    || fail "COPRODUCT_IOS_VERSION is $VERSION but SDKVersion.swift says $source_version"

if [[ -e "$OUT" ]]; then
    [[ -d "$OUT" ]] || fail "$OUT exists and is not a directory"
    [[ -z "$(ls -A "$OUT")" ]] || fail "$OUT is not empty"
fi
mkdir -p "$OUT/xcframework"
OUT="$(cd "$OUT" && pwd)"
echo "releasing iOS $VERSION into $OUT"

step "build the xcframework"
"$REPO_ROOT/scripts/package/ios-release-xcframework.sh" "$OUT/xcframework"

step "license audit"
# The audit takes its paths relative to the repo root
( cd "$REPO_ROOT/scripts/release/flutter" \
    && dart pub get >/dev/null \
    && dart run bin/license_audit.dart \
        --manifest-path ffi/coproduct-ffi-uniffi/Cargo.toml \
        --package-dir sdks/ios \
        --policy scripts/release/ios/license-policy.json \
        --targets aarch64-apple-ios,aarch64-apple-ios-sim,x86_64-apple-ios )

step "stage the mirror"
"$REPO_ROOT/scripts/release/ios/stage-mirror.sh" "$OUT/xcframework" "$OUT/stage" "$VERSION"

step "release gates"
"$REPO_ROOT/scripts/release/ios/gates.sh" "$OUT/stage"
echo "step $STEP took $((SECONDS - step_started))s"

echo
echo "COPRODUCT_IOS_RELEASE_STATUS pass=true"
