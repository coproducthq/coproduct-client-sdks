#!/usr/bin/env bash
# Builds the Swift Package the iOS consumer-test app depends on, at
# build/ios-spm/. It is the tree the release mirror publishes, built from source
# the same way a release builds it, with one difference: the binary target
# points at the xcframework on disk instead of the release download, because
# SwiftPM only fetches binary targets over https
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
output_dir="$repo_root/build/ios-spm"
version_file="$repo_root/sdks/ios/Sources/Coproduct/SDKVersion.swift"

version="$(sed -n 's/^let coproductSDKVersion = "\([^"]*\)".*/\1/p' "$version_file")"
[[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] \
    || { echo "ERROR: coproductSDKVersion in $version_file is '$version', expected X.Y.Z" >&2; exit 1; }

work="$(mktemp -d "${TMPDIR:-/tmp}/coproduct-ios-spm-fixture.XXXXXX")"
trap 'rm -rf "$work"' EXIT
mkdir -p "$work/xcframework"

"$repo_root/scripts/package/ios-release-xcframework.sh" "$work/xcframework"
"$repo_root/scripts/release/ios/stage-mirror.sh" "$work/xcframework" "$work/stage" "$version"

rm -rf "$output_dir"
mkdir -p "$(dirname "$output_dir")"
cp -R "$work/stage/local" "$output_dir"

echo
echo "Fixture written to $output_dir"
echo "Layout:"
(cd "$output_dir" && find . -maxdepth 2 -not -path '*/\.*' | sort)
