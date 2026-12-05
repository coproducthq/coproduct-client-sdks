#!/usr/bin/env bash
# Boot the simulator the iOS gates run on and print its UDID on stdout, so a
# caller can capture it. Everything else goes to stderr
#
# Usage: boot-sim.sh [--no-wait] <runtime> <name>
#   <runtime>  a simulator runtime identifier, such as
#              com.apple.CoreSimulator.SimRuntime.iOS-26-5
#   <name>     a device name on that runtime, such as "iPhone 17"
#   --no-wait  start the boot and return at once, so a job can overlap the
#              boot with its build and call this again to wait
#
# The device is picked by UDID from the runtime and name together, because a
# name alone can match a simulator on another runtime
set -euo pipefail

trap 'echo "boot-sim time: ${SECONDS}s" >&2' EXIT

wait_for_ready=yes
if [[ "${1:-}" == "--no-wait" ]]; then
    wait_for_ready=no
    shift
fi
usage="usage: $0 [--no-wait] <runtime> <name>"
RUNTIME="${1:?$usage}"
NAME="${2:?$usage}"

fail() { echo "boot-sim: FAIL, $*" >&2; exit 1; }

# A bundle id nothing installs, so the readiness probe never removes a real app
PROBE_BUNDLE=app.coproduct.boot-probe

device_field() {
    xcrun simctl list devices available -j \
        | jq -r --arg rt "$RUNTIME" --arg name "$NAME" --arg field "$1" \
            '[.devices[$rt] // [] | .[] | select(.name == $name) | .[$field]] | first // empty'
}

UDID="$(device_field udid)"
if [[ -z "$UDID" ]]; then
    xcrun simctl list runtimes >&2
    fail "no available \"$NAME\" simulator on $RUNTIME"
fi

# Booting a booted or booting device is an error, so only a shut down one is
# booted. That makes a second call, the one that waits, safe
if [[ "$(device_field state)" == "Shutdown" ]]; then
    xcrun simctl boot "$UDID" >&2 || fail "could not boot $UDID"
fi

if [[ "$wait_for_ready" == no ]]; then
    echo "boot started for $NAME on $RUNTIME: $UDID" >&2
    echo "$UDID"
    exit 0
fi

xcrun simctl bootstatus "$UDID" -b >&2 || fail "$UDID never finished booting"

# A simulator keeps setting itself up for minutes after it reports booted, and
# until then simctl calls the gates make under a short limit can stall. Wait
# until an uninstall of an absent app answers promptly
ready=no
for attempt in $(seq 1 30); do
    probe_start=$SECONDS
    xcrun simctl uninstall "$UDID" "$PROBE_BUNDLE" >/dev/null 2>&1 || true
    took=$((SECONDS - probe_start))
    echo "uninstall probe $attempt took ${took}s" >&2
    if [[ "$took" -le 3 ]]; then ready=yes; break; fi
    sleep 10
done
[[ "$ready" == yes ]] || fail "the simulator never answered simctl uninstall within 3s"

echo "booted $NAME on $RUNTIME: $UDID" >&2
echo "$UDID"
echo "COPRODUCT_IOS_BOOT_SIM_STATUS pass=true" >&2
