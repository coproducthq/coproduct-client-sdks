#!/usr/bin/env bash
# Prove the project rewrite confirm.sh relies on gives Xcode a valid project
# that depends on the mirror at exactly one version. The rest of confirm.sh
# needs a published mirror release, so it only runs for real in a release
#
# macOS only, because Xcode's plist parser is plutil
set -euo pipefail
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)"
APP_SOURCE="$REPO_ROOT/consumer-tests/ios/CoproductConsumerIOS"
REWRITE="$REPO_ROOT/scripts/release/ios/remote-package.mjs"

fail() { echo "confirm.test: FAIL, $*" >&2; exit 1; }

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

cp -R "$APP_SOURCE" "$WORK/app"
PBXPROJ="$WORK/app/CoproductConsumerIOS.xcodeproj/project.pbxproj"
node "$REWRITE" "$PBXPROJ" 1.2.3 || fail "the rewrite failed"
plutil -lint "$PBXPROJ" >/dev/null || fail "Xcode's parser rejects the rewritten project"

objects="$(plutil -convert json -o - "$PBXPROJ" | jq '.objects')"
project="$(jq -c '[.[] | select(.isa == "PBXProject")] | first' <<<"$objects")"
ref="$(jq -r '.packageReferences | if length == 1 then .[0] else empty end' <<<"$project")"
[[ -n "$ref" ]] || fail "the project does not hold exactly one package reference: $project"
remote="$(jq -c --arg id "$ref" '.[$id]' <<<"$objects")"
[[ "$(jq -r '.isa' <<<"$remote")" == XCRemoteSwiftPackageReference ]] || fail "the package reference is $remote"
[[ "$(jq -r '.repositoryURL' <<<"$remote")" == https://github.com/coproducthq/coproduct-ios-sdk ]] \
    || fail "the package reference points at $(jq -r '.repositoryURL' <<<"$remote")"
[[ "$(jq -c '.requirement' <<<"$remote")" == '{"kind":"exactVersion","version":"1.2.3"}' ]] \
    || fail "the requirement is $(jq -c '.requirement' <<<"$remote")"
[[ "$(jq '[.[] | select(.isa == "XCLocalSwiftPackageReference")] | length' <<<"$objects")" == 0 ]] \
    || fail "a local package reference is left"

product="$(jq -c '[.[] | select(.isa == "XCSwiftPackageProductDependency")]' <<<"$objects")"
[[ "$(jq -c --arg id "$ref" '.' <<<"$product")" == "[{\"isa\":\"XCSwiftPackageProductDependency\",\"package\":\"$ref\",\"productName\":\"Coproduct\"}]" ]] \
    || fail "the product dependencies are $product"

[[ "$(plutil -extract NSAppTransportSecurity.NSAllowsLocalNetworking raw -o - "$WORK/app/Info.plist")" == true ]] \
    || fail "the app copy has no NSAllowsLocalNetworking"

echo "confirm.test: PASS"
