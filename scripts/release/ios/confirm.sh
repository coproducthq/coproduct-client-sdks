#!/usr/bin/env bash
# Prove a published mirror release works the way a developer gets it. A copy
# of the core consumer app depends on the mirror at exactly <version>, so
# Xcode resolves the package and downloads the release asset from GitHub,
# then the app builds, launches against a local fixture server, and must
# reach a ready SDK
#
# Usage: confirm.sh <version>
#   <version> is the plain X.Y.Z the mirror published
#
# Environment:
#   COPRODUCT_IOS_SIM_UDID        a booted simulator, from boot-sim.sh
#   COPRODUCT_IOS_LAUNCH_TIMEOUT  seconds each launch may take, default 60
#
# Every failure names its step, and the last line on success is
# COPRODUCT_IOS_CONFIRM_STATUS pass=true
set -euo pipefail

VERSION="${1:?usage: $0 <version>}"
: "${COPRODUCT_IOS_SIM_UDID:?must be the UDID of a booted simulator, from boot-sim.sh}"
UDID="$COPRODUCT_IOS_SIM_UDID"
LAUNCH_TIMEOUT="${COPRODUCT_IOS_LAUNCH_TIMEOUT:-60}"
[[ "$LAUNCH_TIMEOUT" =~ ^[1-9][0-9]*$ ]] \
    || { echo "confirm: COPRODUCT_IOS_LAUNCH_TIMEOUT is '$LAUNCH_TIMEOUT', expected whole seconds" >&2; exit 2; }
[[ "$VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] \
    || { echo "confirm: version is '$VERSION', expected X.Y.Z" >&2; exit 2; }

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)"
FW=coproduct_ffi_uniffiFFI
APP_SOURCE="$REPO_ROOT/consumer-tests/ios/CoproductConsumerIOS"
SCHEME=CoproductConsumerIOS
BUNDLE=app.coproduct.consumer.ios
RESOLVE_ATTEMPTS=3

STEP=setup
fail() {
    echo "confirm: FAIL [$STEP] $*" >&2
    exit 1
}
# The fixture, log stream, and launch steps, shared with gates.sh
# shellcheck source-path=SCRIPTDIR source=launch.sh
source "$REPO_ROOT/scripts/release/ios/launch.sh"

WORK="$(mktemp -d "${TMPDIR:-/tmp}/coproduct-ios-confirm.XXXXXX")"
FIXTURE_PID=""
LOG_STREAM_PID=""
cleanup() {
    if [[ -n "$LOG_STREAM_PID" ]]; then
        pkill -P "$LOG_STREAM_PID" 2>/dev/null || true
        kill "$LOG_STREAM_PID" 2>/dev/null || true
    fi
    xcrun simctl terminate "$UDID" "$BUNDLE" >/dev/null 2>&1 || true
    if [[ -n "$FIXTURE_PID" ]]; then
        # The fixture drains its handlers on SIGTERM, then exits
        kill "$FIXTURE_PID" 2>/dev/null || true
        wait "$FIXTURE_PID" 2>/dev/null || true
    fi
    rm -rf "$WORK"
    echo "confirm time: ${SECONDS}s"
}
trap cleanup EXIT

step_started=$SECONDS
begin() {
    STEP="$1"
    step_started=$SECONDS
    echo
    echo "=== step: $STEP ==="
}
end() { echo "step $STEP passed in $((SECONDS - step_started))s"; }

# --- setup -------------------------------------------------------------------
begin setup
sim_state="$(xcrun simctl list devices -j \
    | jq -r --arg id "$UDID" '[.devices[][] | select(.udid == $id) | .state] | first // empty')"
[[ "$sim_state" == Booted ]] || fail "simulator $UDID is '${sim_state:-missing}', expected Booted"
end

# --- project -----------------------------------------------------------------
# The copy is the core consumer app with its local package swapped for the
# mirror, so its code, Info.plist, and local networking exception are the
# ones the gates already proved
begin project
APP="$WORK/app"
cp -R "$APP_SOURCE" "$APP"
PROJECT="$APP/$SCHEME.xcodeproj"
node "$REPO_ROOT/scripts/release/ios/remote-package.mjs" "$PROJECT/project.pbxproj" "$VERSION" \
    || fail "could not point the app at the mirror"
[[ "$(plutil -extract NSAppTransportSecurity.NSAllowsLocalNetworking raw -o - "$APP/Info.plist" 2>/dev/null)" == true ]] \
    || fail "the app copy lost NSAllowsLocalNetworking, so it could not reach the fixture"
if grep -q 'build/ios-spm' "$PROJECT/project.pbxproj"; then
    fail "the app copy still references the local package"
fi
echo "the app depends on the mirror at exactly $VERSION"
end

# --- resolve -----------------------------------------------------------------
# A tag or asset published moments ago can briefly answer 404, so resolving
# is retried with a growing wait. Each attempt starts from an empty package
# directory, so nothing cached can stand in for the published release
begin resolve
PACKAGES=""
for attempt in $(seq 1 "$RESOLVE_ATTEMPTS"); do
    dir="$(mktemp -d "$WORK/packages.XXXXXX")"
    if xcodebuild -resolvePackageDependencies -project "$PROJECT" -scheme "$SCHEME" \
        -clonedSourcePackagesDirPath "$dir"; then
        PACKAGES="$dir"
        break
    fi
    if ((attempt < RESOLVE_ATTEMPTS)); then
        echo "resolve attempt $attempt failed, retrying in $((attempt * 15))s"
        sleep $((attempt * 15))
    fi
done
[[ -n "$PACKAGES" ]] || fail "could not resolve the mirror at $VERSION in $RESOLVE_ATTEMPTS attempts"
resolved="$PROJECT/project.xcworkspace/xcshareddata/swiftpm/Package.resolved"
[[ -f "$resolved" ]] || fail "resolving wrote no Package.resolved"
pinned="$(jq -r '[.pins[] | select(.identity == "coproduct-ios-sdk") | .state.version] | first // empty' "$resolved")"
[[ "$pinned" == "$VERSION" ]] || fail "Package.resolved pins coproduct-ios-sdk at '$pinned', expected $VERSION"
echo "resolved coproduct-ios-sdk $pinned"
end

# --- build -------------------------------------------------------------------
begin build
xcodebuild build -quiet \
    -project "$PROJECT" -scheme "$SCHEME" -configuration Release \
    -destination "platform=iOS Simulator,id=$UDID" \
    -derivedDataPath "$WORK/derived" \
    -clonedSourcePackagesDirPath "$PACKAGES" \
    -disableAutomaticPackageResolution \
    || fail "the app did not build against the mirror"
SIM_APP="$WORK/derived/Build/Products/Release-iphonesimulator/$SCHEME.app"
EMBEDDED="$SIM_APP/Frameworks/$FW.framework"
[[ -d "$EMBEDDED" ]] || fail "the app does not embed $FW.framework"
embedded_version="$(plutil -extract CFBundleShortVersionString raw -o - "$EMBEDDED/Info.plist" 2>/dev/null || true)"
[[ "$embedded_version" == "$VERSION" ]] \
    || fail "the embedded framework is version '$embedded_version', expected $VERSION"
echo "the app embeds $FW.framework $embedded_version"
end

# --- launch ------------------------------------------------------------------
begin launch
xcrun simctl uninstall "$UDID" "$BUNDLE" >/dev/null 2>&1 || true
xcrun simctl install "$UDID" "$SIM_APP" || fail "could not install the app"

# first_seen_at is stamped in epoch seconds on the first launch. The window
# opens with the clock-skew slack the acceptance suite allows and closes after
# the longest this step can take to launch the app twice
skew=10
now="$(date +%s)"
start_fixture "$((now - skew))" "$((now + 120 + 2 * LAUNCH_TIMEOUT + skew))"

# Location is granted, so the denied answer can only come from the app
# leaving out the CoproductLocation product, as the gates expect
xcrun simctl privacy "$UDID" grant location "$BUNDLE" || fail "could not grant location to $BUNDLE"

attach_log_stream
launch_gate "$BUNDLE" denied
end

echo
echo "COPRODUCT_IOS_CONFIRM_STATUS pass=true"
