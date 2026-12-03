# shellcheck shell=bash
# Launch helpers shared by gates.sh and confirm.sh, sourced rather than run
#
# They start the acceptance fixture, attach a simulator log stream, and launch
# a consumer app against the fixture until it logs a ready SDK
#
# The caller sets UDID, LAUNCH_TIMEOUT, WORK, and REPO_ROOT, defines fail, and
# in its exit trap stops FIXTURE_PID and LOG_STREAM_PID, which start empty

# The consumer apps' existing well-formed test key
SDK_KEY=cpk_mob_0123456789abcdefghjkmnpqrstvwxyz
# The consumer apps' MARKETING_VERSION and CURRENT_PROJECT_VERSION
APP_VERSION=1.0
APP_BUILD=1

# start_fixture <first-seen floor> <first-seen ceiling> starts the fixture in
# the background and sets ENDPOINT once it is ready
start_fixture() {
    local first_seen_floor="$1" first_seen_ceiling="$2"
    ( cd "$REPO_ROOT/scripts/acceptance" && dart pub get >/dev/null ) || fail "dart pub get failed in scripts/acceptance"
    fixture_out="$WORK/fixture.out"
    fixture_err="$WORK/fixture.err"
    (
        cd "$REPO_ROOT/scripts/acceptance" || exit
        exec dart run bin/fixture.dart --platform ios --key "$SDK_KEY" \
            --version "$APP_VERSION" --build "$APP_BUILD" --session-count 1 \
            --first-seen-floor "$first_seen_floor" --first-seen-ceiling "$first_seen_ceiling"
    ) >"$fixture_out" 2>"$fixture_err" &
    FIXTURE_PID=$!
    local port=""
    for _ in $(seq 1 120); do
        port="$(sed -nE 's/^COPRODUCT_FIXTURE_READY port=([0-9]+)$/\1/p' "$fixture_out" | head -1)"
        [[ -n "$port" ]] && break
        kill -0 "$FIXTURE_PID" 2>/dev/null || { cat "$fixture_err" >&2; fail "the fixture exited before it was ready"; }
        sleep 1
    done
    [[ -n "$port" ]] || { cat "$fixture_err" >&2; fail "the fixture printed no COPRODUCT_FIXTURE_READY within 120s"; }
    ENDPOINT="http://127.0.0.1:$port"
    echo "fixture ready at $ENDPOINT"
}

# attach_log_stream starts the simulator log stream and returns once it is
# attached, so no launch after it can log before the stream sees it. The
# consumer apps log under the same subsystem, so each line is matched to the
# launch by its process id
attach_log_stream() {
    log_capture="$WORK/log.ndjson"
    xcrun simctl spawn "$UDID" log stream --style ndjson \
        --predicate 'eventMessage CONTAINS "COPRODUCT_IOS_"' >"$log_capture" 2>&1 &
    LOG_STREAM_PID=$!
    local attached=no
    for _ in $(seq 1 60); do
        if grep -q 'Filtering the log data' "$log_capture" 2>/dev/null; then attached=yes; break; fi
        kill -0 "$LOG_STREAM_PID" 2>/dev/null || break
        sleep 0.5
    done
    [[ "$attached" == yes ]] || { cat "$log_capture" >&2; fail "log stream did not attach"; }
}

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
