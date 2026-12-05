#!/usr/bin/env bash
# Stages the mirror from a fake xcframework and checks the exact tree a release
# would push, its README banner, and that nothing internal rides along.
# macOS only, because staging zips with ditto
set -euo pipefail
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)"
STAGE_SCRIPT="$REPO_ROOT/scripts/release/ios/stage-mirror.sh"
FW=coproduct_ffi_uniffiFFI
BANNER='> Read-only mirror of the Coproduct iOS SDK, published from [coproduct-client-sdks](https://github.com/coproducthq/coproduct-client-sdks). Open issues and pull requests there.'

fail() { echo "stage-mirror.test: FAIL, $*" >&2; exit 1; }

[[ -x "$STAGE_SCRIPT" ]] || fail "$STAGE_SCRIPT is missing or not executable"

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

# A fake xcframework out dir, shaped like ios-release-xcframework.sh output
OUT="$WORK/out"
for slice in ios-arm64 ios-arm64_x86_64-simulator; do
    mkdir -p "$OUT/$FW.xcframework/$slice/$FW.framework"
    touch "$OUT/$FW.xcframework/$slice/$FW.framework/$FW"
done
touch "$OUT/$FW.xcframework/Info.plist"
mkdir -p "$OUT/bindings"
echo '// fake bindings' > "$OUT/bindings/coproduct_ffi_uniffi.swift"

STAGE="$WORK/stage"
out="$("$STAGE_SCRIPT" "$OUT" "$STAGE" 1.2.3 2>&1)" || fail "staging failed: $out"
[[ "$out" == *"COPRODUCT_IOS_STAGE_STATUS pass=true"* ]] || fail "no status line: $out"

MIRROR="$STAGE/mirror"

# The exact mirror tree. Sources and license texts are listed from the repo, so
# a stray file in the mirror or a dropped one both fail
expected="$WORK/expected"
{
    printf '%s\n' CHANGELOG.md LICENSE NOTICE-MPL-SOURCE.md NOTICE-THIRD-PARTY.md \
        Package.swift README.md Sources/CoproductFFI/coproduct_ffi_uniffi.swift
    (cd "$REPO_ROOT/sdks/ios" && find Sources/Coproduct Sources/CoproductLocation third_party_licenses \
        -type f ! -name '.*')
} | LC_ALL=C sort > "$expected"
(cd "$MIRROR" && find . -type f | sed 's|^\./||' | LC_ALL=C sort) > "$WORK/actual"
diff -u "$expected" "$WORK/actual" >&2 || fail "mirror file list differs from the expected tree"

# The bindings come from the build output, not the checked-in static copy
grep -q 'fake bindings' "$MIRROR/Sources/CoproductFFI/coproduct_ffi_uniffi.swift" \
    || fail "the bindings did not come from the xcframework out dir"

first_line="$(head -n 1 "$MIRROR/README.md")"
[[ "$first_line" == "$BANNER" ]] || fail "README first line is '$first_line'"
tail -n +3 "$MIRROR/README.md" | cmp -s - "$REPO_ROOT/sdks/ios/README.md" \
    || fail "README body is not sdks/ios/README.md"

leaks="$(grep -rlE 'coproduct-engineering|BACKLOG|docs/superpowers' "$MIRROR" || true)"
[[ -z "$leaks" ]] || fail "internal references in the mirror: $leaks"

grep -q 'url: "https://github.com/coproducthq/coproduct-ios-sdk/releases/download/1.2.3/' "$MIRROR/Package.swift" \
    || fail "mirror Package.swift is not the url form"

# The release asset and its checksum
ZIP="$STAGE/$FW.xcframework.zip"
[[ -f "$ZIP" ]] || fail "missing $ZIP"
checksum="$(cat "$STAGE/checksum")"
[[ "$checksum" =~ ^[0-9a-f]{64}$ ]] || fail "checksum is '$checksum'"
[[ "$checksum" == "$(shasum -a 256 "$ZIP" | awk '{print $1}')" ]] || fail "checksum does not match the zip"
grep -q "checksum: \"$checksum\"" "$MIRROR/Package.swift" || fail "mirror Package.swift has another checksum"
zip_list="$(unzip -l "$ZIP")"
[[ "$zip_list" == *" $FW.xcframework/Info.plist"* ]] || fail "zip does not hold the xcframework at its top level"

# The local package is the mirror plus the xcframework, with a path manifest
LOCAL="$STAGE/local"
[[ -f "$LOCAL/$FW.xcframework/Info.plist" ]] || fail "local package has no xcframework"
grep -q "path: \"$FW.xcframework\"" "$LOCAL/Package.swift" || fail "local Package.swift is not the path form"
(cd "$LOCAL" && find . -type f ! -path "./$FW.xcframework/*" ! -name Package.swift | sed 's|^\./||' | LC_ALL=C sort) \
    > "$WORK/local"
grep -v '^Package.swift$' "$expected" | diff -u - "$WORK/local" >&2 || fail "local package is not the mirror tree"

# A stage dir that already holds files is refused rather than overwritten
mkdir -p "$WORK/used" && touch "$WORK/used/keep"
if "$STAGE_SCRIPT" "$OUT" "$WORK/used" 1.2.3 >/dev/null 2>&1; then
    fail "a non-empty stage dir was accepted"
fi
if "$STAGE_SCRIPT" "$OUT" "$WORK/badversion" ios-v1.2.3 >/dev/null 2>&1; then
    fail "a monorepo tag was accepted as the version"
fi

# A notice link to a file the mirror does not ship is refused. The script
# finds the SDK from its own location, so it runs from a copy of the repo
# pieces it reads, with one broken link in the MPL notice
FAKE="$WORK/repo"
mkdir -p "$FAKE/scripts/release/ios" "$FAKE/sdks/ios/Sources"
cp "$STAGE_SCRIPT" "$REPO_ROOT/scripts/release/ios/manifest.mjs" "$FAKE/scripts/release/ios/"
cp "$REPO_ROOT/LICENSE" "$FAKE/"
(cd "$REPO_ROOT/sdks/ios" && cp -R README.md CHANGELOG.md NOTICE-MPL-SOURCE.md NOTICE-THIRD-PARTY.md \
    third_party_licenses "$FAKE/sdks/ios/")
cp -R "$REPO_ROOT/sdks/ios/Sources/Coproduct" "$REPO_ROOT/sdks/ios/Sources/CoproductLocation" \
    "$FAKE/sdks/ios/Sources/"
out="$("$FAKE/scripts/release/ios/stage-mirror.sh" "$OUT" "$WORK/fake-good" 1.2.3 2>&1)" \
    || fail "the copied repo does not stage before the link is broken: $out"
printf '\nSee [the missing text](third_party_licenses/missing-LICENSE).\n' \
    >> "$FAKE/sdks/ios/NOTICE-MPL-SOURCE.md"
if out="$("$FAKE/scripts/release/ios/stage-mirror.sh" "$OUT" "$WORK/fake-broken" 1.2.3 2>&1)"; then
    fail "a notice link to a file the mirror does not ship was accepted"
fi
[[ "$out" == *"NOTICE-MPL-SOURCE.md links to third_party_licenses/missing-LICENSE"* ]] \
    || fail "the broken notice link was refused for another reason: $out"

echo "stage-mirror.test: PASS"
