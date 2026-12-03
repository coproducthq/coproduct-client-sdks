#!/usr/bin/env bash
# Prove a staged iOS release works in an app before it can be published. Both
# consumer apps build against the staged local package, the device archives
# are held to what App Store Connect checks, the location product is shown to
# be the only thing that links CoreLocation, and both apps launch against a
# local fixture server and reach a ready SDK
#
# Usage: gates.sh <stage-dir>
#   <stage-dir> is what stage-mirror.sh wrote. Its local/ package replaces
#   build/ios-spm, which the consumer apps depend on
#
# Environment:
#   COPRODUCT_IOS_SIM_UDID        a booted simulator, from boot-sim.sh
#   COPRODUCT_IOS_LAUNCH_TIMEOUT  seconds each launch may take, default 60
#
# Every failure names its gate, and the last line on success is
# COPRODUCT_IOS_RELEASE_GATES_STATUS pass=true
set -euo pipefail

STAGE="${1:?usage: $0 <stage-dir>}"
: "${COPRODUCT_IOS_SIM_UDID:?must be the UDID of a booted simulator, from boot-sim.sh}"
UDID="$COPRODUCT_IOS_SIM_UDID"
LAUNCH_TIMEOUT="${COPRODUCT_IOS_LAUNCH_TIMEOUT:-60}"
[[ "$LAUNCH_TIMEOUT" =~ ^[1-9][0-9]*$ ]] \
    || { echo "gates: COPRODUCT_IOS_LAUNCH_TIMEOUT is '$LAUNCH_TIMEOUT', expected whole seconds" >&2; exit 2; }

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)"
FW=coproduct_ffi_uniffiFFI
INSTALL_NAME="@rpath/$FW.framework/$FW"
MIN_OS=15.0
SPM_DIR="$REPO_ROOT/build/ios-spm"
FRAMEWORK_CHECK="$REPO_ROOT/scripts/audit/apple-framework-check.sh"
# The consumer apps' existing well-formed test key
SDK_KEY=cpk_mob_0123456789abcdefghjkmnpqrstvwxyz
# The consumer apps' MARKETING_VERSION and CURRENT_PROJECT_VERSION
APP_VERSION=1.0
APP_BUILD=1

CORE_PROJECT="$REPO_ROOT/consumer-tests/ios/CoproductConsumerIOS/CoproductConsumerIOS.xcodeproj"
CORE_SCHEME=CoproductConsumerIOS
CORE_BUNDLE=app.coproduct.consumer.ios
CORE_VIEW="$REPO_ROOT/consumer-tests/ios/CoproductConsumerIOS/CoproductConsumerIOS/ContentView.swift"
LOC_PROJECT="$REPO_ROOT/consumer-tests/ios-location/CoproductConsumerIOSLocation/CoproductConsumerIOSLocation.xcodeproj"
LOC_SCHEME=CoproductConsumerIOSLocation
LOC_BUNDLE=app.coproduct.consumer.ios.location
LOC_VIEW="$REPO_ROOT/consumer-tests/ios-location/CoproductConsumerIOSLocation/CoproductConsumerIOSLocation/ContentView.swift"

GATE=setup
fail() {
    echo "gates: FAIL [$GATE] $*" >&2
    exit 1
}

WORK="$(mktemp -d "${TMPDIR:-/tmp}/coproduct-ios-gates.XXXXXX")"
FIXTURE_PID=""
LOG_STREAM_PID=""
BUILD_PIDS=()
cleanup() {
    local pid
    # A build is a pipeline in a subshell, so its children are stopped too
    for pid in ${BUILD_PIDS[@]+"${BUILD_PIDS[@]}"} $LOG_STREAM_PID; do
        pkill -P "$pid" 2>/dev/null || true
        kill "$pid" 2>/dev/null || true
    done
    xcrun simctl terminate "$UDID" "$CORE_BUNDLE" >/dev/null 2>&1 || true
    xcrun simctl terminate "$UDID" "$LOC_BUNDLE" >/dev/null 2>&1 || true
    if [[ -n "$FIXTURE_PID" ]]; then
        # The fixture drains its handlers on SIGTERM, then exits
        kill "$FIXTURE_PID" 2>/dev/null || true
        wait "$FIXTURE_PID" 2>/dev/null || true
    fi
    rm -rf "$WORK"
    echo "gates time: ${SECONDS}s"
}
trap cleanup EXIT

gate_started=$SECONDS
begin() {
    GATE="$1"
    gate_started=$SECONDS
    echo
    echo "=== gate: $GATE ==="
}
end() { echo "gate $GATE passed in $((SECONDS - gate_started))s"; }

# --- setup -------------------------------------------------------------------
begin setup
[[ -d "$STAGE/local" && -f "$STAGE/local/Package.swift" ]] || fail "$STAGE/local is not a staged package"
[[ -d "$STAGE/local/$FW.xcframework" ]] || fail "$STAGE/local has no $FW.xcframework"
sim_state="$(xcrun simctl list devices -j \
    | jq -r --arg id "$UDID" '[.devices[][] | select(.udid == $id) | .state] | first // empty')"
[[ "$sim_state" == Booted ]] || fail "simulator $UDID is '${sim_state:-missing}', expected Booted"

# The apps reference build/ios-spm by relative path, so the staged package is
# copied there. A copy rather than a symlink, because the gitignore rule for
# build directories does not match a symlink
rm -rf "$SPM_DIR"
mkdir -p "$(dirname "$SPM_DIR")"
cp -R "$STAGE/local" "$SPM_DIR"
echo "using $STAGE/local as $SPM_DIR"
end

# --- consumer parity ---------------------------------------------------------
# The twin proves what the core app proves plus location, which holds only
# while the code is the same apart from the location opt-in. Comments and
# blank lines are ignored, so the twin may explain its extra lines
begin consumer-parity
code_lines() { grep -vE '^[[:space:]]*(//.*)?$' "$1"; }
if ! diff <(code_lines "$CORE_VIEW") \
    <(code_lines "$LOC_VIEW" | grep -vxE 'import CoproductLocation|[[:space:]]*Coproduct\.registerLocationSupport\(\)') >&2; then
    fail "the two ContentView.swift files differ beyond the twin's CoproductLocation import and registerLocationSupport() call"
fi
grep -qx 'import CoproductLocation' "$LOC_VIEW" || fail "the location app does not import CoproductLocation"
grep -qE '^[[:space:]]*Coproduct\.registerLocationSupport\(\)$' "$LOC_VIEW" \
    || fail "the location app does not call Coproduct.registerLocationSupport()"
end

# --- builds ------------------------------------------------------------------
begin builds
# build_app <label> <project> <scheme>, run in the background. Each app gets
# its own derived data, and every output line is prefixed with the label so
# the two concurrent logs stay readable
build_app() {
    local label="$1" project="$2" scheme="$3"
    local derived="$WORK/$label/derived"
    {
        xcodebuild archive -quiet \
            -project "$project" -scheme "$scheme" -configuration Release \
            -destination generic/platform=iOS \
            -archivePath "$WORK/$label/device.xcarchive" \
            -derivedDataPath "$derived" \
            CODE_SIGNING_ALLOWED=NO \
        && xcodebuild build -quiet \
            -project "$project" -scheme "$scheme" -configuration Release \
            -destination "platform=iOS Simulator,id=$UDID" \
            -derivedDataPath "$derived"
    } 2>&1 | sed -l "s/^/[$label] /"
}
build_app core "$CORE_PROJECT" "$CORE_SCHEME" &
BUILD_PIDS+=($!)
build_app location "$LOC_PROJECT" "$LOC_SCHEME" &
BUILD_PIDS+=($!)
core_status=0
wait "${BUILD_PIDS[0]}" || core_status=$?
location_status=0
wait "${BUILD_PIDS[1]}" || location_status=$?
BUILD_PIDS=()
[[ "$core_status" -eq 0 ]] || fail "the core app did not build (exit $core_status)"
[[ "$location_status" -eq 0 ]] || fail "the location app did not build (exit $location_status)"

CORE_ARCHIVE="$WORK/core/device.xcarchive"
LOC_ARCHIVE="$WORK/location/device.xcarchive"
CORE_DEVICE_APP="$CORE_ARCHIVE/Products/Applications/$CORE_SCHEME.app"
LOC_DEVICE_APP="$LOC_ARCHIVE/Products/Applications/$LOC_SCHEME.app"
CORE_SIM_APP="$WORK/core/derived/Build/Products/Release-iphonesimulator/$CORE_SCHEME.app"
LOC_SIM_APP="$WORK/location/derived/Build/Products/Release-iphonesimulator/$LOC_SCHEME.app"
for app in "$CORE_DEVICE_APP" "$LOC_DEVICE_APP" "$CORE_SIM_APP" "$LOC_SIM_APP"; do
    [[ -d "$app" ]] || fail "the build produced no $app"
done
end

# --- device archive checks ---------------------------------------------------
# manifest_has <manifest> <string> is true when the privacy manifest names the
# string as a value anywhere
manifest_has() {
    plutil -convert xml1 -o - "$1" | grep -qF "<string>$2</string>"
}

uuids() { dwarfdump --uuid "$1" | awk '{print $3, $2}' | sort; }

# check_device_archive <label> <archive> <app>
check_device_archive() {
    local label="$1" archive="$2" app="$3"
    local fw="$app/Frameworks/$FW.framework"
    local exe
    exe="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleExecutable' "$app/Info.plist")"

    [[ -d "$fw" ]] || fail "$label: Frameworks/$FW.framework is missing from the archived app"

    otool -L "$app/$exe" | grep -qF "$INSTALL_NAME " \
        || fail "$label: the app binary does not load $INSTALL_NAME"
    [[ "$(otool -D "$fw/$FW" | sed -n 2p)" == "$INSTALL_NAME" ]] \
        || fail "$label: the embedded framework's install name is not $INSTALL_NAME"

    "$FRAMEWORK_CHECK" ios "$fw" >&2 \
        || fail "$label: apple-framework-check.sh ios rejects the embedded framework"

    local dsym="$archive/dSYMs/$FW.framework.dSYM/Contents/Resources/DWARF/$FW"
    [[ -f "$dsym" ]] || fail "$label: the archive has no $FW.framework.dSYM"
    local binary_uuids dsym_uuids
    binary_uuids="$(uuids "$fw/$FW")"
    dsym_uuids="$(uuids "$dsym")"
    [[ -n "$binary_uuids" && "$binary_uuids" == "$dsym_uuids" ]] \
        || fail "$label: dSYM UUIDs [$dsym_uuids] do not match the embedded binary [$binary_uuids]"

    local minos
    minos="$(vtool -show-build "$fw/$FW" | awk '$1 == "minos" {print $2; exit}')"
    [[ "$minos" == "$MIN_OS" ]] || fail "$label: the embedded framework's minos is '$minos', expected $MIN_OS"

    [[ -f "$fw/PrivacyInfo.xcprivacy" ]] || fail "$label: the embedded framework has no PrivacyInfo.xcprivacy"
    manifest_has "$fw/PrivacyInfo.xcprivacy" C617.1 \
        || fail "$label: the framework's privacy manifest does not declare C617.1"

    local sdk_manifest="$app/Coproduct_Coproduct.bundle/PrivacyInfo.xcprivacy"
    [[ -f "$sdk_manifest" ]] || fail "$label: Coproduct_Coproduct.bundle/PrivacyInfo.xcprivacy is missing"
    local wanted
    for wanted in CA92.1 NSPrivacyCollectedDataTypeDeviceID \
        NSPrivacyCollectedDataTypeUserID NSPrivacyCollectedDataTypePurchaseHistory; do
        manifest_has "$sdk_manifest" "$wanted" \
            || fail "$label: Coproduct_Coproduct.bundle's privacy manifest does not declare $wanted"
    done

    # The App Store readiness checks, on a copy so the archive stays as built
    # Inside out, as Xcode signs: every embedded framework, then the app
    local signed
    signed="$WORK/$label/signed/$(basename "$app")"
    mkdir -p "$(dirname "$signed")"
    cp -R "$app" "$signed"
    local embedded
    for embedded in "$signed/Frameworks/"*; do
        /usr/bin/codesign --force --sign - --preserve-metadata=identifier,entitlements \
            "$embedded" 2>/dev/null \
            || fail "$label: codesign could not sign $(basename "$embedded")"
    done
    /usr/bin/codesign --force --sign - "$signed" 2>/dev/null \
        || fail "$label: codesign could not sign the app"
    /usr/bin/codesign --verify --deep --strict --verbose=2 "$signed" >&2 \
        || fail "$label: the re-signed app fails strict verification"
    python3 - "$signed/Frameworks/$FW.framework/_CodeSignature/CodeResources" <<'SEALED' \
        || fail "$label: the framework does not seal PrivacyInfo.xcprivacy into its signature"
import plistlib, sys
sys.exit(0 if 'PrivacyInfo.xcprivacy' in plistlib.load(open(sys.argv[1], 'rb')).get('files2', {}) else 1)
SEALED

    echo "$label: device archive checks passed"
}

begin device-archive
check_device_archive core "$CORE_ARCHIVE" "$CORE_DEVICE_APP"
check_device_archive location "$LOC_ARCHIVE" "$LOC_DEVICE_APP"
[[ -f "$LOC_DEVICE_APP/Coproduct_CoproductLocation.bundle/PrivacyInfo.xcprivacy" ]] \
    || fail "location: Coproduct_CoproductLocation.bundle/PrivacyInfo.xcprivacy is missing"
end

# --- simulator framework check -----------------------------------------------
begin simulator-framework
for app in "$CORE_SIM_APP" "$LOC_SIM_APP"; do
    "$FRAMEWORK_CHECK" iossimulator "$app/Frameworks/$FW.framework" >&2 \
        || fail "apple-framework-check.sh iossimulator rejects the framework in $(basename "$app")"
done
end

# --- location isolation ------------------------------------------------------
begin location-isolation
core_bin="$CORE_DEVICE_APP/$CORE_SCHEME"
loc_bin="$LOC_DEVICE_APP/$LOC_SCHEME"
# The framework is what carries the location APIs. Swift weakly links its
# libswiftCoreLocation overlay into any app whose imported system modules
# import CoreLocation, and that overlay alone brings no location code
if otool -L "$core_bin" | grep -F /CoreLocation.framework/ >&2; then
    fail "the core app links CoreLocation"
fi
if nm -um "$core_bin" | grep -F CLLocationManager >&2; then
    fail "the core app references CLLocationManager"
fi
[[ ! -e "$CORE_DEVICE_APP/Coproduct_CoproductLocation.bundle" ]] \
    || fail "the core app embeds the CoproductLocation resource bundle"
otool -L "$loc_bin" | grep -qF /CoreLocation.framework/ \
    || fail "the location app does not link CoreLocation, so the opt-in product carries no location"
echo "core app: no CoreLocation, location app: links CoreLocation"
end

# --- launch ------------------------------------------------------------------
begin launch
for bundle in "$CORE_BUNDLE" "$LOC_BUNDLE"; do
    xcrun simctl uninstall "$UDID" "$bundle" >/dev/null 2>&1 || true
done
xcrun simctl install "$UDID" "$CORE_SIM_APP" || fail "could not install the core app"
xcrun simctl install "$UDID" "$LOC_SIM_APP" || fail "could not install the location app"

# first_seen_at is stamped in epoch seconds on the first launch. The window
# opens with the clock-skew slack the acceptance suite allows and closes after
# the longest this gate can take to launch both apps, twice each
skew=10
now="$(date +%s)"
first_seen_floor=$((now - skew))
first_seen_ceiling=$((now + 120 + 4 * LAUNCH_TIMEOUT + skew))

( cd "$REPO_ROOT/scripts/acceptance" && dart pub get >/dev/null ) || fail "dart pub get failed in scripts/acceptance"
fixture_out="$WORK/fixture.out"
fixture_err="$WORK/fixture.err"
(
    cd "$REPO_ROOT/scripts/acceptance"
    exec dart run bin/fixture.dart --platform ios --key "$SDK_KEY" \
        --version "$APP_VERSION" --build "$APP_BUILD" --session-count 1 \
        --first-seen-floor "$first_seen_floor" --first-seen-ceiling "$first_seen_ceiling"
) >"$fixture_out" 2>"$fixture_err" &
FIXTURE_PID=$!
port=""
for _ in $(seq 1 120); do
    port="$(sed -nE 's/^COPRODUCT_FIXTURE_READY port=([0-9]+)$/\1/p' "$fixture_out" | head -1)"
    [[ -n "$port" ]] && break
    kill -0 "$FIXTURE_PID" 2>/dev/null || { cat "$fixture_err" >&2; fail "the fixture exited before it was ready"; }
    sleep 1
done
[[ -n "$port" ]] || { cat "$fixture_err" >&2; fail "the fixture printed no COPRODUCT_FIXTURE_READY within 120s"; }
ENDPOINT="http://127.0.0.1:$port"
echo "fixture ready at $ENDPOINT"

# Location is granted to both apps, so the core app's denied answer can only
# come from the missing CoproductLocation product, not from the permission
for bundle in "$CORE_BUNDLE" "$LOC_BUNDLE"; do
    xcrun simctl privacy "$UDID" grant location "$bundle" || fail "could not grant location to $bundle"
done

# Both apps log under the same subsystem, so each line is matched to the
# launch by its process id
log_capture="$WORK/log.ndjson"
xcrun simctl spawn "$UDID" log stream --style ndjson \
    --predicate 'eventMessage CONTAINS "COPRODUCT_IOS_"' >"$log_capture" 2>&1 &
LOG_STREAM_PID=$!
attached=no
for _ in $(seq 1 60); do
    if grep -q 'Filtering the log data' "$log_capture" 2>/dev/null; then attached=yes; break; fi
    kill -0 "$LOG_STREAM_PID" 2>/dev/null || break
    sleep 0.5
done
[[ "$attached" == yes ]] || { cat "$log_capture" >&2; fail "log stream did not attach"; }

# messages_for <pid> prints the status messages that process logged
messages_for() {
    jq -Rr --argjson pid "$1" \
        'fromjson? | select(.processID == $pid) | .eventMessage' "$log_capture"
}

# launch_once <bundle> <expected location>, true once the launch logs a ready
# SDK and the expected permission answer
launch_once() {
    local bundle="$1" location="$2"
    xcrun simctl terminate "$UDID" "$bundle" >/dev/null 2>&1 || true
    local launched pid
    launched="$(SIMCTL_CHILD_COPRODUCT_SDK_KEY="$SDK_KEY" \
        SIMCTL_CHILD_COPRODUCT_API_BASE_URL="$ENDPOINT" \
        SIMCTL_CHILD_COPRODUCT_ENDPOINT="$ENDPOINT" \
        xcrun simctl launch "$UDID" "$bundle")" || { echo "could not launch $bundle" >&2; return 1; }
    pid="${launched##*: }"
    [[ "$pid" =~ ^[0-9]+$ ]] || { echo "simctl launch printed '$launched', expected a pid" >&2; return 1; }
    echo "launched $bundle as pid $pid"

    local deadline=$((SECONDS + LAUNCH_TIMEOUT)) messages consumer permission
    while ((SECONDS < deadline)); do
        messages="$(messages_for "$pid")"
        consumer="$(grep -m1 '^COPRODUCT_IOS_CONSUMER_STATUS ' <<<"$messages" || true)"
        permission="$(grep -m1 '^COPRODUCT_IOS_PERMISSION_STATUS ' <<<"$messages" || true)"
        if [[ -n "$consumer" && -n "$permission" ]]; then
            echo "$bundle: $consumer"
            echo "$bundle: $permission"
            if [[ " $consumer " == *" ready=true state=ready "* \
                && "$permission" == "COPRODUCT_IOS_PERMISSION_STATUS location=$location" ]]; then
                return 0
            fi
            echo "$bundle: expected ready=true state=ready and location=$location" >&2
            return 1
        fi
        sleep 1
    done
    echo "$bundle: no status lines within ${LAUNCH_TIMEOUT}s, saw [${messages}]" >&2
    return 1
}

# A wrong install name or a broken embed fails every time, so one relaunch
# hides nothing real and absorbs a simulator that was slow to settle
launch_gate() {
    local bundle="$1" location="$2"
    launch_once "$bundle" "$location" && return 0
    echo "$bundle: relaunching once"
    launch_once "$bundle" "$location" \
        || { tail -20 "$fixture_err" >&2; fail "$bundle did not reach ready=true state=ready with location=$location"; }
}
launch_gate "$CORE_BUNDLE" denied
launch_gate "$LOC_BUNDLE" granted
end

# --- privacy -----------------------------------------------------------------
begin privacy
"$REPO_ROOT/scripts/release/ios/privacy-check.sh" || fail "privacy-check.sh failed"
end

echo
echo "COPRODUCT_IOS_RELEASE_GATES_STATUS pass=true"
