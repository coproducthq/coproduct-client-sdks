#!/usr/bin/env bash
# Proves privacy-check.sh passes on the real manifests and fails, by name, when
# the framework manifests drift, CoreLocation leaks into the base target, or the
# base manifest stops declaring a data type the analytics events collect
set -euo pipefail
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)"
CHECK="$REPO_ROOT/scripts/release/ios/privacy-check.sh"

if [[ ! -x "$CHECK" ]]; then
    echo "privacy-check.test: FAIL, $CHECK is missing or not executable" >&2
    exit 1
fi

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

fresh_copy() {
    local dest="$1"
    rm -rf "$dest"
    mkdir -p "$dest/sdks/ios/Framework" "$dest/sdks/ios/Sources" \
        "$dest/ffi/coproduct-ffi-frb/apple" "$dest/sdks/react-native/coproduct/native"
    cp "$REPO_ROOT/sdks/ios/Framework/PrivacyInfo.xcprivacy" "$dest/sdks/ios/Framework/"
    cp "$REPO_ROOT/ffi/coproduct-ffi-frb/apple/PrivacyInfo.xcprivacy" "$dest/ffi/coproduct-ffi-frb/apple/"
    cp "$REPO_ROOT/sdks/react-native/coproduct/native/PrivacyInfo.xcprivacy" "$dest/sdks/react-native/coproduct/native/"
    cp -R "$REPO_ROOT/sdks/ios/Sources/Coproduct" "$dest/sdks/ios/Sources/Coproduct"
    cp -R "$REPO_ROOT/sdks/ios/Sources/CoproductLocation" "$dest/sdks/ios/Sources/CoproductLocation"
}

expect_pass() {
    local root="$1" out
    if ! out="$("$CHECK" "$root" 2>&1)"; then
        echo "privacy-check.test: FAIL, baseline was refused: $out" >&2
        exit 1
    fi
    case "$out" in
        *"COPRODUCT_IOS_PRIVACY_STATUS pass=true"*) ;;
        *) echo "privacy-check.test: FAIL, no status line: $out" >&2; exit 1 ;;
    esac
}

expect_fail() {
    local root="$1" needle="$2" out
    if out="$("$CHECK" "$root" 2>&1)"; then
        echo "privacy-check.test: FAIL, mutation '$needle' was accepted" >&2
        exit 1
    fi
    case "$out" in
        *"$needle"*) ;;
        *) echo "privacy-check.test: FAIL, refusal did not name '$needle': $out" >&2; exit 1 ;;
    esac
}

first_source() {
    find "$1/sdks/ios/Sources/Coproduct" -name '*.swift' | sort | head -n 1
}

T="$WORK/repo"
fresh_copy "$T"
expect_pass "$T"

# Mutation: one framework manifest differs
fresh_copy "$T"
printf '<!-- drift -->\n' >> "$T/sdks/ios/Framework/PrivacyInfo.xcprivacy"
expect_fail "$T" "framework manifests differ"

# Mutation: the base target imports CoreLocation
fresh_copy "$T"
printf 'import CoreLocation\n' >> "$(first_source "$T")"
expect_fail "$T" "CoreLocation in Coproduct"

# Mutation: the events are collected without Coarse Location declared
fresh_copy "$T"
sed -i '' 's/NSPrivacyCollectedDataTypeCoarseLocation/NSPrivacyCollectedDataTypePreciseLocation/' "$T/sdks/ios/Sources/Coproduct/PrivacyInfo.xcprivacy"
expect_fail "$T" "collected data types"

# Mutation: the events are collected without Product Interaction declared
fresh_copy "$T"
sed -i '' 's/NSPrivacyCollectedDataTypeProductInteraction/NSPrivacyCollectedDataTypeOtherUsageData/' "$T/sdks/ios/Sources/Coproduct/PrivacyInfo.xcprivacy"
expect_fail "$T" "collected data types"

# Mutation: a shorthand collected-data key is not the full type string
fresh_copy "$T"
sed -i '' 's/NSPrivacyCollectedDataTypeUserID/UserID/' "$T/sdks/ios/Sources/Coproduct/PrivacyInfo.xcprivacy"
expect_fail "$T" "collected data types"

echo "privacy-check.test: pass"
