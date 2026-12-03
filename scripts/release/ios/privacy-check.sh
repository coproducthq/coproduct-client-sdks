#!/usr/bin/env bash
# Checks the iOS SDK's privacy manifests and the source facts they depend on
# Usage: privacy-check.sh [repo-root]
# Needs plutil, so it runs on macOS
set -euo pipefail
ROOT="${1:-$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)}"

IOS="$ROOT/sdks/ios"
BASE_MANIFEST="$IOS/Sources/Coproduct/PrivacyInfo.xcprivacy"
FRAMEWORK_MANIFESTS=(
    "$IOS/Framework/PrivacyInfo.xcprivacy"
    "$ROOT/ffi/coproduct-ffi-frb/apple/PrivacyInfo.xcprivacy"
    "$ROOT/sdks/react-native/coproduct/native/PrivacyInfo.xcprivacy"
)

fail() {
    echo "privacy-check: FAIL, $1" >&2
    exit 1
}

# The three framework manifests ship the same bytes on every platform
for manifest in "${FRAMEWORK_MANIFESTS[@]:1}"; do
    cmp -s "${FRAMEWORK_MANIFESTS[0]}" "$manifest" \
        || fail "framework manifests differ: ${FRAMEWORK_MANIFESTS[0]} and $manifest"
done

# Location stays out of the base target so apps that skip CoproductLocation
# never link CoreLocation
if grep -rnE 'CoreLocation|CLLocation|CLAuthorization' "$IOS/Sources/Coproduct" >&2; then
    fail "CoreLocation in Coproduct"
fi

# Every manifest under sdks/ios is well-formed
MANIFESTS=()
while IFS= read -r manifest; do
    MANIFESTS+=("$manifest")
done < <(find "$IOS" -name '*.xcprivacy' -not -path '*/.build/*' | sort)
[[ ${#MANIFESTS[@]} -gt 0 ]] || fail "no manifests found under $IOS"
for manifest in "${MANIFESTS[@]}"; do
    plutil -lint "$manifest" >/dev/null || fail "invalid manifest: $manifest"
done

# The base manifest names the full type strings, since a shorthand key is
# accepted by plutil but means nothing to App Store Connect
[[ -f "$BASE_MANIFEST" ]] || fail "missing $BASE_MANIFEST"
extract_types() {
    local count i
    count="$(plutil -extract NSPrivacyCollectedDataTypes raw -o - "$BASE_MANIFEST")"
    for ((i = 0; i < count; i++)); do
        plutil -extract "NSPrivacyCollectedDataTypes.$i.NSPrivacyCollectedDataType" raw -o - "$BASE_MANIFEST"
    done
}
ACTUAL_TYPES="$(extract_types | sort | tr '\n' ' ')"
WANTED_TYPES="NSPrivacyCollectedDataTypeDeviceID NSPrivacyCollectedDataTypePurchaseHistory NSPrivacyCollectedDataTypeUserID "
HAS_COARSE=false
case " $ACTUAL_TYPES" in
    *" NSPrivacyCollectedDataTypeCoarseLocation "*) HAS_COARSE=true ;;
esac

# The collect endpoint stores a country, which is Coarse Location
if grep -rqF 'v1/collect' "$IOS/Sources"; then
    [[ "$HAS_COARSE" == true ]] || fail "collect without coarse location"
else
    [[ "$ACTUAL_TYPES" == "$WANTED_TYPES" ]] \
        || fail "collected data types are '$ACTUAL_TYPES', expected '$WANTED_TYPES'"
fi

API_TYPE="$(plutil -extract NSPrivacyAccessedAPITypes.0.NSPrivacyAccessedAPIType raw -o - "$BASE_MANIFEST")"
API_REASON="$(plutil -extract NSPrivacyAccessedAPITypes.0.NSPrivacyAccessedAPITypeReasons.0 raw -o - "$BASE_MANIFEST")"
[[ "$API_TYPE" == "NSPrivacyAccessedAPICategoryUserDefaults" && "$API_REASON" == "CA92.1" ]] \
    || fail "UserDefaults CA92.1 entry missing from $BASE_MANIFEST"

echo "COPRODUCT_IOS_PRIVACY_STATUS pass=true"
