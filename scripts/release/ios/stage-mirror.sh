#!/usr/bin/env bash
# Stage the exact tree the read-only iOS mirror publishes, the release asset
# that goes with it, and a local copy the gates can build against without a
# download
#
# Usage: stage-mirror.sh <xcframework-out-dir> <stage-dir> <version>
#   <xcframework-out-dir> is what ios-release-xcframework.sh wrote
#   <stage-dir> must not exist yet, or be empty
#   <version> is the plain X.Y.Z the mirror tags
#
# Writes:
#   <stage>/mirror/                                 the mirror tree, url manifest
#   <stage>/coproduct_ffi_uniffiFFI.xcframework.zip  the release asset
#   <stage>/checksum                                the asset's SwiftPM checksum
#   <stage>/local/                                  mirror plus the xcframework, path manifest
set -euo pipefail

usage="usage: $0 <xcframework-out-dir> <stage-dir> <version>"
OUT_DIR="${1:?$usage}"
STAGE="${2:?$usage}"
VERSION="${3:?$usage}"

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)"
MANIFEST="$REPO_ROOT/scripts/release/ios/manifest.mjs"
SDK="$REPO_ROOT/sdks/ios"
FW=coproduct_ffi_uniffiFFI
ASSET="$FW.xcframework.zip"
BANNER='> Read-only mirror of the Coproduct iOS SDK, published from [coproduct-client-sdks](https://github.com/coproducthq/coproduct-client-sdks). Open issues and pull requests there.'

fail() { echo "ERROR: $*" >&2; exit 1; }

[[ "$VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || fail "version is '$VERSION', expected X.Y.Z"
[[ -d "$OUT_DIR/$FW.xcframework" ]] || fail "missing $OUT_DIR/$FW.xcframework"
[[ -f "$OUT_DIR/bindings/coproduct_ffi_uniffi.swift" ]] || fail "missing $OUT_DIR/bindings/coproduct_ffi_uniffi.swift"

# Nothing here deletes, so a mistyped stage dir can never cost anyone files
if [[ -e "$STAGE" ]]; then
    [[ -d "$STAGE" ]] || fail "$STAGE exists and is not a directory"
    [[ -z "$(ls -A "$STAGE")" ]] || fail "$STAGE is not empty"
fi
mkdir -p "$STAGE"
STAGE="$(cd "$STAGE" && pwd)"
OUT_DIR="$(cd "$OUT_DIR" && pwd)"

# --- mirror tree -------------------------------------------------------------
MIRROR="$STAGE/mirror"
mkdir -p "$MIRROR/Sources/CoproductFFI"
cp -R "$SDK/Sources/Coproduct" "$MIRROR/Sources/Coproduct"
cp -R "$SDK/Sources/CoproductLocation" "$MIRROR/Sources/CoproductLocation"
# The bindings come from the same build as the framework, so the two always
# agree on the FFI surface
cp "$OUT_DIR/bindings/coproduct_ffi_uniffi.swift" "$MIRROR/Sources/CoproductFFI/"
{
    printf '%s\n\n' "$BANNER"
    cat "$SDK/README.md"
} > "$MIRROR/README.md"
cp "$SDK/CHANGELOG.md" "$SDK/NOTICE-THIRD-PARTY.md" "$SDK/NOTICE-MPL-SOURCE.md" "$MIRROR/"
cp "$REPO_ROOT/LICENSE" "$MIRROR/"
cp -R "$SDK/third_party_licenses" "$MIRROR/third_party_licenses"
# Editor and Finder droppings in a local checkout never ship
find "$MIRROR" -name '.*' -type f -delete

leaks="$(grep -rlE 'coproduct-engineering|BACKLOG|docs/superpowers' "$MIRROR" || true)"
[[ -z "$leaks" ]] || fail "internal references in the mirror tree: $leaks"

# Every relative link in the notices must open a file the mirror ships, since
# the notices are how the mirror meets its license terms
for notice in NOTICE-MPL-SOURCE.md NOTICE-THIRD-PARTY.md; do
    while IFS= read -r target; do
        case "$target" in
            *://* | mailto:* | '#'*) continue ;;
        esac
        path="${target%%#*}"
        case "/$path/" in
            //* | */../*) fail "$notice links outside the mirror: $target" ;;
        esac
        [[ -f "$MIRROR/$path" ]] || fail "$notice links to $target, which the mirror does not ship"
    done < <(grep -oE '\]\([^)[:space:]]+' "$MIRROR/$notice" | sed 's/^](//')
done

# --- release asset -----------------------------------------------------------
ZIP="$STAGE/$ASSET"
ditto -c -k --sequesterRsrc --keepParent "$OUT_DIR/$FW.xcframework" "$ZIP"
checksum="$(shasum -a 256 "$ZIP" | awk '{print $1}')"
printf '%s\n' "$checksum" > "$STAGE/checksum"

node "$MANIFEST" render --version "$VERSION" --checksum "$checksum" > "$MIRROR/Package.swift"

# --- local package -----------------------------------------------------------
LOCAL="$STAGE/local"
cp -R "$MIRROR" "$LOCAL"
ditto "$OUT_DIR/$FW.xcframework" "$LOCAL/$FW.xcframework"
node "$MANIFEST" render --path "$FW.xcframework" > "$LOCAL/Package.swift"

# --- consistency -------------------------------------------------------------
# The gates build the local package, so it must be the shipped manifest in all
# but the binary's location, and the shipped one must name this release's asset
node "$MANIFEST" same-outside-binary "$MIRROR/Package.swift" "$LOCAL/Package.swift" \
    || fail "the local manifest differs from the mirror one outside the binary target"
node "$MANIFEST" check "$MIRROR/Package.swift" --version "$VERSION" --zip "$ZIP" \
    || fail "the mirror manifest does not match the staged release asset"

echo "staged $VERSION into $STAGE (checksum $checksum)"
echo "COPRODUCT_IOS_STAGE_STATUS pass=true"
