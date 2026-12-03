#!/usr/bin/env bash
# Prove publish-mirror.sh publishes in the safe order, re-runs cleanly after a
# partial failure, and writes nothing when it refuses. Nothing here reaches
# GitHub: a fake gh on PATH serves the releases API from files, and the mirror
# is a local bare repository that git reaches through a url rewrite. A hook in
# the bare repository logs each push into the same call log as gh, so the log
# holds the whole order
#
# Portable to Linux and macOS. Needs git, jq, node, python3, zip, and unzip
set -uo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)"
PUBLISH="$REPO_ROOT/scripts/release/ios/publish-mirror.sh"
MANIFEST="$REPO_ROOT/scripts/release/ios/manifest.mjs"
FW=coproduct_ffi_uniffiFFI
ASSET="$FW.xcframework.zip"
MIRROR_URL=https://github.com/coproducthq/coproduct-ios-sdk.git
SOURCE=1111111111111111111111111111111111111111
OTHER_SOURCE=2222222222222222222222222222222222222222
REAL_GIT="$(command -v git)"

fail=0
T="$(mktemp -d "${TMPDIR:-/tmp}/coproduct-publish-mirror-test.XXXXXX")"
trap 'rm -rf "$T"' EXIT

ok() { printf '  ok   %s\n' "$1"; }
bad() { printf '  FAIL %s\n' "$1"; fail=1; }

for tool in git jq node python3 zip unzip; do
    command -v "$tool" >/dev/null || { echo "publish-mirror.test: $tool is required" >&2; exit 1; }
done
[[ -x "$PUBLISH" ]] || { echo "publish-mirror.test: $PUBLISH is missing or not executable" >&2; exit 1; }

sha_of() {
    if command -v sha256sum >/dev/null 2>&1; then sha256sum "$1" | awk '{print $1}'
    else shasum -a 256 "$1" | awk '{print $1}'; fi
}

tgit() { "$REAL_GIT" -c user.name=t -c user.email=t@example.com -c commit.gpgsign=false "$@"; }

# --- fake gh -----------------------------------------------------------------
# Serves the calls publish-mirror.sh makes from $FAKE_GH_STATE: releases.json,
# immutable.json, and assets/<id>. Logs one label per call to calls.log. A
# file named fail-<label> makes that call fail. Publishing creates the tag in
# the bare repository, as GitHub does. Anything else is refused, so a changed
# call can never pass by accident
mkdir -p "$T/fakebin"
cat > "$T/fakebin/gh" <<'GH'
#!/usr/bin/env bash
set -euo pipefail
S="${FAKE_GH_STATE:?}"
REPO=repos/coproducthq/coproduct-ios-sdk
log() { echo "$1" >> "$S/calls.log"; }
maybe_fail() { if [[ -e "$S/fail-$1" ]]; then echo "gh: injected failure in $1 (HTTP 500)" >&2; exit 1; fi; }
refuse() { echo "fake gh: unexpected call: $ARGS" >&2; echo "unexpected $ARGS" >> "$S/calls.log"; exit 64; }
ARGS="$*"
[[ -n "${GH_TOKEN:-}" ]] || { echo "fake gh: GH_TOKEN is not set" >&2; exit 4; }

if [[ "$1" == auth ]]; then
    [[ "$ARGS" == "auth setup-git --hostname github.com" ]] || refuse
    log setup-git
    exit 0
fi
[[ "$1" == api ]] || refuse
shift
method=GET path='' accept='' input='' paginate=no fields=()
while (($#)); do
    case "$1" in
        -X) method="$2"; shift 2 ;;
        -H) [[ "$2" == "Accept: "* ]] && accept="${2#Accept: }"; shift 2 ;;
        --input) input="$2"; shift 2 ;;
        --paginate) paginate=yes; shift ;;
        -f|-F) fields+=("$2"); shift 2 ;;
        -*) refuse ;;
        *) [[ -z "$path" ]] || refuse; path="$1"; shift ;;
    esac
done
field() {
    local f
    for f in ${fields[@]+"${fields[@]}"}; do [[ "$f" == "$1="* ]] && { echo "${f#*=}"; return; }; done
    return 1
}
next_id() { local n; n="$(cat "$S/next-id")"; echo $((n + 1)) > "$S/next-id"; echo "$n"; }
db() { jq "$@" "$S/releases.json"; }
save() { local tmp; tmp="$(mktemp)"; jq "$@" "$S/releases.json" > "$tmp"; mv "$tmp" "$S/releases.json"; }

case "$method $path" in
    "GET $REPO/immutable-releases")
        log immutable; maybe_fail immutable
        # GitHub answers 404 when the setting is off, as gh reports it
        if [[ ! -e "$S/immutable.json" ]]; then
            echo '{"message":"Not Found"}'
            echo 'gh: Not Found (HTTP 404)' >&2
            exit 1
        fi
        cat "$S/immutable.json" ;;
    "GET $REPO/releases?per_page=100")
        [[ "$paginate" == yes ]] || refuse
        log list; maybe_fail list
        cat "$S/releases.json" ;;
    "GET $REPO/releases/assets/"*)
        [[ "$accept" == application/octet-stream ]] || refuse
        id="${path##*/}"
        log "download $id"; maybe_fail download
        if [[ -e "$S/corrupt-download" ]]; then echo corrupted; else cat "$S/assets/$id"; fi ;;
    "DELETE $REPO/releases/"*)
        id="${path##*/}"
        log "delete $id"; maybe_fail delete
        [[ "$(db --argjson id "$id" '[.[] | select(.id == $id)] | length')" == 1 ]] || refuse
        save --argjson id "$id" 'map(select(.id != $id))' ;;
    "POST $REPO/releases")
        log create; maybe_fail create
        [[ "$(field draft)" == true ]] || refuse
        id="$(next_id)"
        save --argjson id "$id" --arg tag "$(field tag_name)" --arg target "$(field target_commitish)" \
            --arg name "$(field name)" \
            '. + [{id: $id, tag_name: $tag, target_commitish: $target, name: $name, draft: true, assets: []}]'
        db --argjson id "$id" '.[] | select(.id == $id)' ;;
    "POST https://uploads.github.com/$REPO/releases/"*"/assets?name=coproduct_ffi_uniffiFFI.xcframework.zip")
        rid="${path#https://uploads.github.com/$REPO/releases/}"
        rid="${rid%%/*}"
        log "upload $rid"; maybe_fail upload
        [[ -f "$input" ]] || refuse
        aid="$(next_id)"
        mkdir -p "$S/assets"
        cp "$input" "$S/assets/$aid"
        size="$(wc -c < "$input" | tr -d ' ')"
        save --argjson rid "$rid" --argjson aid "$aid" --argjson size "$size" \
            'map(if .id == $rid then .assets += [{id: $aid, name: "coproduct_ffi_uniffiFFI.xcframework.zip", size: $size, state: "uploaded"}] else . end)'
        echo "{\"id\": $aid, \"name\": \"coproduct_ffi_uniffiFFI.xcframework.zip\", \"size\": $size, \"state\": \"uploaded\"}" ;;
    "PATCH $REPO/releases/"*)
        id="${path##*/}"
        [[ "$(field draft)" == false ]] || refuse
        log "publish $id"; maybe_fail publish
        save --argjson id "$id" 'map(if .id == $id then .draft = false else . end)'
        release="$(db --argjson id "$id" '.[] | select(.id == $id)')"
        git --git-dir="$FAKE_BARE" tag "$(jq -r .tag_name <<<"$release")" "$(jq -r .target_commitish <<<"$release")"
        echo "$release" ;;
    *) refuse ;;
esac
GH
chmod +x "$T/fakebin/gh"

# A git wrapper that logs every push's arguments and, when race-push exists,
# lands someone else's commit on main just before the push, so a forced push
# would destroy it
cat > "$T/fakebin/git" <<GIT
#!/usr/bin/env bash
for arg in "\$@"; do
    if [[ "\$arg" == push ]]; then
        printf '%s\n' "\$*" >> "\$FAKE_GH_STATE/push-args.log"
        if [[ -e "\$FAKE_GH_STATE/race-push" ]]; then
            rm -f "\$FAKE_GH_STATE/race-push"
            "$REAL_GIT" clone -q --branch main "\$FAKE_BARE" "\$FAKE_GH_STATE/racer" 2>/dev/null
            echo racer > "\$FAKE_GH_STATE/racer/RACER"
            "$REAL_GIT" -C "\$FAKE_GH_STATE/racer" add -A
            "$REAL_GIT" -C "\$FAKE_GH_STATE/racer" -c user.name=r -c user.email=r@example.com commit -q -m racer
            RACER=1 "$REAL_GIT" -C "\$FAKE_GH_STATE/racer" push -q origin HEAD:refs/heads/main 2>/dev/null \
                || touch "\$FAKE_GH_STATE/race-failed"
        fi
        break
    fi
done
exec "$REAL_GIT" "\$@"
GIT
chmod +x "$T/fakebin/git"

# --- stages ------------------------------------------------------------------
# make_stage <dir> <manifest version> <plist version> builds what
# stage-mirror.sh writes, with a fake framework whose Info.plist carries the
# plist version in the XML the release build writes
make_stage() {
    local dir="$1" version="$2" plist_version="$3" slice
    mkdir -p "$dir/mirror/Sources/Coproduct" "$dir/fw"
    for slice in ios-arm64 ios-arm64_x86_64-simulator; do
        mkdir -p "$dir/fw/$FW.xcframework/$slice/$FW.framework"
        echo "binary $slice" > "$dir/fw/$FW.xcframework/$slice/$FW.framework/$FW"
        cat > "$dir/fw/$FW.xcframework/$slice/$FW.framework/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleExecutable</key><string>$FW</string>
  <key>CFBundleShortVersionString</key><string>$plist_version</string>
  <key>CFBundleVersion</key><string>$plist_version</string>
</dict>
</plist>
PLIST
    done
    echo '<plist/>' > "$dir/fw/$FW.xcframework/Info.plist"
    (cd "$dir/fw" && zip -qrX "$dir/$ASSET" "$FW.xcframework")
    sha_of "$dir/$ASSET" > "$dir/checksum"
    node "$MANIFEST" render --version "$version" --checksum "$(cat "$dir/checksum")" > "$dir/mirror/Package.swift"
    echo "# Coproduct $version" > "$dir/mirror/README.md"
    echo "public let marker = \"$version\"" > "$dir/mirror/Sources/Coproduct/Marker.swift"
    rm -rf "$dir/fw"
}

# hostile_zip <stage> <kind> adds one unsafe entry to the staged zip, then
# rewrites the checksum and the manifest to match, so the entry is the only
# thing wrong with the stage. A symlink comes from zip itself, and the names
# zip refuses to write come from python's zipfile
hostile_zip() {
    local dir="$1" kind="$2"
    case "$kind" in
        symlink)
            mkdir "$dir/unz"
            (cd "$dir/unz" && unzip -q "$dir/$ASSET" && ln -s /etc/hosts "$FW.xcframework/escape" \
                && rm "$dir/$ASSET" && zip -qryX "$dir/$ASSET" "$FW.xcframework")
            rm -rf "$dir/unz" ;;
        absolute) python3 -I -c 'import sys, zipfile; zipfile.ZipFile(sys.argv[1], "a").writestr("/abs", "x\n")' "$dir/$ASSET" ;;
        parent) python3 -I -c 'import sys, zipfile; zipfile.ZipFile(sys.argv[1], "a").writestr(sys.argv[2], "x\n")' \
            "$dir/$ASSET" "$FW.xcframework/../../escaped" ;;
    esac
    sha_of "$dir/$ASSET" > "$dir/checksum"
    node "$MANIFEST" render --version 1.0.0 --checksum "$(cat "$dir/checksum")" > "$dir/mirror/Package.swift"
}

# --- cases -------------------------------------------------------------------
# new_case <name> [seed] sets C, BARE, STATE, and STAGE. seed is "main" for a
# mirror that already holds one release on main, or "empty" for a mirror with
# no commits at all
new_case() {
    C="$T/$1"
    BARE="$C/mirror.git"
    STATE="$C/state"
    STAGE="$C/stage"
    mkdir -p "$STATE" "$C/runner"
    echo '[]' > "$STATE/releases.json"
    echo '{"enabled": true, "enforced_by_owner": false}' > "$STATE/immutable.json"
    echo 100 > "$STATE/next-id"
    : > "$STATE/calls.log"
    # HEAD names main, as on GitHub, whatever this machine's default branch is
    tgit init -q --bare --initial-branch=main "$BARE"
    cat > "$BARE/hooks/post-receive" <<HOOK
#!/bin/sh
[ -n "\${RACER:-}" ] && exit 0
while read old new ref; do echo "push \$ref" >> "$STATE/calls.log"; done
HOOK
    chmod +x "$BARE/hooks/post-receive"
    if [[ "${2:-main}" == main ]]; then
        tgit init -q --initial-branch=main "$C/seed"
        echo old > "$C/seed/README.md"
        tgit -C "$C/seed" add -A
        tgit -C "$C/seed" commit -q -m "Release 0.9.0"
        tgit -C "$C/seed" push -q "$BARE" HEAD:refs/heads/main 2>/dev/null
        : > "$STATE/calls.log"
    fi
    make_stage "$STAGE" 1.0.0 1.0.0
}

# publish <version> [source commit] runs the script against the case and
# leaves its output in OUT and its status in STATUS. CHECK_ONLY=1 passes
# --check-only. It runs from a directory
# whose .git leads nowhere, so no git call can lean on the caller's repository
publish() {
    mkdir -p "$C/cwd"
    echo "gitdir: $C/nowhere" > "$C/cwd/.git"
    OUT="$(cd "$C/cwd" && env PATH="$T/fakebin:$PATH" \
        GH_TOKEN=test-token \
        SOURCE_COMMIT="${2:-$SOURCE}" \
        RUNNER_TEMP="$C/runner" \
        FAKE_GH_STATE="$STATE" \
        FAKE_BARE="$BARE" \
        GIT_ALLOW_PROTOCOL=file \
        GIT_CONFIG_COUNT=1 \
        GIT_CONFIG_KEY_0="url.file://$BARE.insteadOf" \
        GIT_CONFIG_VALUE_0="$MIRROR_URL" \
        bash "$PUBLISH" ${CHECK_ONLY:+--check-only} "$STAGE" "$1" 2>&1)"
    STATUS=$?
}

calls() { tr '\n' ' ' < "$STATE/calls.log" | sed 's/ $//'; }
main_sha() { tgit --git-dir="$BARE" rev-parse -q --verify refs/heads/main; }
refs_of() { tgit --git-dir="$BARE" for-each-ref --format='%(objectname) %(refname)'; }
snapshot() { { refs_of; cat "$STATE/releases.json"; } > "$C/snapshot"; }
unchanged() { [[ "$( { refs_of; cat "$STATE/releases.json"; } )" == "$(cat "$C/snapshot")" ]]; }
no_write_calls() { ! grep -qE '^(push|delete|create|upload|publish) ' "$STATE/calls.log" && ! grep -q '^create$' "$STATE/calls.log"; }
release_json() { jq -c --arg v "$1" '[.[] | select(.tag_name == $v)]' "$STATE/releases.json"; }
trailers_of() { tgit --git-dir="$BARE" log -1 --format=%B "$1" | tgit --git-dir="$BARE" interpret-trailers --parse; }
expect_trailers() { printf 'Source-Commit: %s\nSource-Tag: ios-v1.0.0' "${1:-$SOURCE}"; }

# Every published case ends the same way: one published 1.0.0 on the mirror
# commit, whose asset is byte for byte the staged zip and whose tag points at
# the commit
check_published() {
    local label="$1" commit release aid
    commit="$(main_sha)"
    release="$(release_json 1.0.0)"
    [[ "$(jq length <<<"$release")" == 1 ]] || { bad "$label: expected one 1.0.0 release, got $release"; return; }
    [[ "$(jq -r '.[0].draft' <<<"$release")" == false ]] || bad "$label: the release is still a draft"
    [[ "$(jq -r '.[0].target_commitish' <<<"$release")" == "$commit" ]] || bad "$label: the release does not target main"
    [[ "$(tgit --git-dir="$BARE" rev-parse -q --verify refs/tags/1.0.0)" == "$commit" ]] || bad "$label: tag 1.0.0 is not on main"
    aid="$(jq -r '.[0].assets | map(select(.name == "coproduct_ffi_uniffiFFI.xcframework.zip")) | .[0].id' <<<"$release")"
    cmp -s "$STATE/assets/$aid" "$STAGE/$ASSET" || bad "$label: the published asset is not the staged zip"
    [[ "$(trailers_of "$commit")" == "$(expect_trailers)" ]] || bad "$label: the mirror commit trailers are [$(trailers_of "$commit")]"
    [[ "$(tgit --git-dir="$BARE" log -1 --format=%s "$commit")" == "Release 1.0.0" ]] || bad "$label: the mirror commit subject is wrong"
    [[ "$OUT" == *"COPRODUCT_IOS_PUBLISH_STATUS pass=true"* ]] || bad "$label: no status line"
    [[ "$OUT" == *"mirror-commit=$commit"* ]] || bad "$label: no mirror-commit line"
}

echo "publish-mirror.test"

# --- the order of a first publish onto an existing mirror --------------------
new_case order
old_main="$(main_sha)"
publish 1.0.0
if [[ "$STATUS" -eq 0 ]]; then
    echo "  call order: $(calls)"
    expected="immutable list setup-git push refs/heads/main list create upload 100 download 101 publish 100"
    [[ "$(calls)" == "$expected" ]] && ok "the call order is immutable check, push, draft, upload, download, publish" \
        || bad "the call order is [$(calls)], expected [$expected]"
    check_published order
    [[ "$(tgit --git-dir="$BARE" rev-parse "$(main_sha)^")" == "$old_main" ]] \
        && ok "the release commit fast-forwards the old main" || bad "the release commit is not a child of the old main"
    tgit -C "$C" clone -q "$BARE" check 2>/dev/null
    diff -r -x .git "$C/check" "$STAGE/mirror" >/dev/null && ok "the mirror tree is exactly the staged tree" \
        || bad "the mirror tree differs from the staged tree"
    [[ "$OUT" == *$'\npublished\n'* ]] && ok "prints published" || bad "no published line: $OUT"
else
    bad "a first publish exited $STATUS: $OUT"
fi

# --- the check-only mode -----------------------------------------------------
new_case check-only
snapshot
CHECK_ONLY=1 publish 1.0.0
[[ "$STATUS" -eq 0 && "$(calls)" == "immutable list setup-git" && "$OUT" == *"COPRODUCT_IOS_PUBLISH_CHECK_STATUS pass=true"* \
    && "$OUT" != *"COPRODUCT_IOS_PUBLISH_STATUS"* && "$OUT" != *already-published* ]] && unchanged \
    && ok "--check-only passes a good stage after the read-only checks alone, with no writes" \
    || bad "--check-only on a good stage exited $STATUS with calls [$(calls)]: $OUT"

new_case check-only-immutable-off
echo '{"enabled": false, "enforced_by_owner": false}' > "$STATE/immutable.json"
snapshot
CHECK_ONLY=1 publish 1.0.0
[[ "$STATUS" -eq 5 && "$(calls)" == immutable ]] && unchanged \
    && ok "--check-only refuses when immutable releases is off: exit 5, no writes" \
    || bad "--check-only with immutable releases off exited $STATUS with calls [$(calls)]"

new_case check-only-dotgit
mkdir -p "$STAGE/mirror/.git"
echo '[core]' > "$STAGE/mirror/.git/config"
snapshot
CHECK_ONLY=1 publish 1.0.0
[[ "$STATUS" -eq 4 && -z "$(calls)" ]] && unchanged \
    && ok "--check-only refuses a staged mirror/.git: exit 4, before any gh call" \
    || bad "--check-only with a staged mirror/.git exited $STATUS with calls [$(calls)]"

new_case check-only-published-other
mkdir -p "$STATE/assets" && echo "another build" > "$STATE/assets/7"
echo '[{"id": 6, "tag_name": "1.0.0", "target_commitish": "'"$(main_sha)"'", "draft": false, "assets": [{"id": 7, "name": "coproduct_ffi_uniffiFFI.xcframework.zip"}]}]' > "$STATE/releases.json"
snapshot
CHECK_ONLY=1 publish 1.0.0
[[ "$STATUS" -eq 3 && "$(calls)" == "immutable list download 7" ]] && unchanged && no_write_calls \
    && ok "--check-only refuses a published 1.0.0 with another asset: exit 3, no writes" \
    || bad "--check-only with a mismatched published asset exited $STATUS with calls [$(calls)]"

new_case check-only-two-published
echo '[{"id": 6, "tag_name": "1.0.0", "draft": false, "assets": []}, {"id": 8, "tag_name": "1.0.0", "draft": false, "assets": []}]' > "$STATE/releases.json"
snapshot
CHECK_ONLY=1 publish 1.0.0
[[ "$STATUS" -eq 3 && "$(calls)" == "immutable list" ]] && unchanged \
    && ok "--check-only refuses two published 1.0.0 releases: exit 3, no writes" \
    || bad "--check-only with two published releases exited $STATUS with calls [$(calls)]"

new_case check-only-stray-tag
tgit --git-dir="$BARE" tag 1.0.0 "$(main_sha)"
snapshot
CHECK_ONLY=1 publish 1.0.0
[[ "$STATUS" -eq 3 && "$(calls)" == "immutable list setup-git" && "$OUT" == *"tag but no published release"* ]] && unchanged \
    && ok "--check-only refuses a stray 1.0.0 tag: exit 3, no writes" \
    || bad "--check-only with a stray tag exited $STATUS with calls [$(calls)]: $OUT"

new_case check-only-published-same
mkdir -p "$STATE/assets" && cp "$STAGE/$ASSET" "$STATE/assets/7"
echo '[{"id": 6, "tag_name": "1.0.0", "target_commitish": "'"$(main_sha)"'", "draft": false, "assets": [{"id": 7, "name": "coproduct_ffi_uniffiFFI.xcframework.zip"}]}]' > "$STATE/releases.json"
snapshot
CHECK_ONLY=1 publish 1.0.0
[[ "$STATUS" -eq 0 && "$(calls)" == "immutable list download 7" && "$OUT" == *$'already-published\n'* \
    && "$OUT" == *"COPRODUCT_IOS_PUBLISH_CHECK_STATUS pass=true"* && "$OUT" != *"COPRODUCT_IOS_PUBLISH_STATUS"* ]] && unchanged \
    && ok "--check-only on an already published identical asset exits 0 and says already-published" \
    || bad "--check-only with the same published asset exited $STATUS with calls [$(calls)]: $OUT"

# --- refusals write nothing --------------------------------------------------
new_case immutable-off
echo '{"enabled": false, "enforced_by_owner": false}' > "$STATE/immutable.json"
snapshot
publish 1.0.0
[[ "$STATUS" -eq 5 ]] && ok "refuses when immutable releases is off: exit 5" || bad "immutable releases off exited $STATUS: $OUT"
[[ "$(calls)" == immutable ]] && unchanged && ok "refuses when immutable releases is off: no writes" \
    || bad "immutable releases off made calls [$(calls)]"

new_case immutable-404
rm "$STATE/immutable.json"
snapshot
publish 1.0.0
[[ "$STATUS" -eq 5 && "$(calls)" == immutable ]] && unchanged \
    && ok "refuses when the immutable releases lookup is a 404: exit 5, no writes" \
    || bad "an immutable releases 404 exited $STATUS with calls [$(calls)]"

new_case immutable-error
touch "$STATE/fail-immutable"
snapshot
publish 1.0.0
[[ "$STATUS" -eq 1 ]] && unchanged && no_write_calls && ok "an immutable-releases lookup error exits 1, retryable, with no writes" \
    || bad "an immutable-releases lookup error exited $STATUS with calls [$(calls)]"

new_case staged-version
make_stage "$C/stage-9" 1.0.0 9.9.9
STAGE="$C/stage-9"
snapshot
publish 1.0.0
[[ "$STATUS" -eq 4 && -z "$(calls)" ]] && unchanged && ok "staged version differs from the tag: exit 4, no writes, before any gh call" \
    || bad "a framework version of 9.9.9 exited $STATUS with calls [$(calls)]: $OUT"

# The framework says 1.0.1, so only the manifest check can refuse
new_case manifest-version
make_stage "$C/stage-manifest" 1.0.0 1.0.1
STAGE="$C/stage-manifest"
snapshot
publish 1.0.1
[[ "$STATUS" -eq 4 && -z "$(calls)" ]] && unchanged && ok "a manifest for another version: exit 4, no writes" \
    || bad "a 1.0.0 manifest published as 1.0.1 exited $STATUS with calls [$(calls)]"

new_case checksum-file
echo 0000000000000000000000000000000000000000000000000000000000000000 > "$STAGE/checksum"
snapshot
publish 1.0.0
[[ "$STATUS" -eq 4 && -z "$(calls)" ]] && unchanged && ok "a checksum file that is not the zip's: exit 4, no writes" \
    || bad "a wrong checksum file exited $STATUS with calls [$(calls)]"

# A .git under the staged mirror would be copied over the clone's own .git,
# and no staged part is a dotfile, so any hidden component is refused
new_case stage-dotgit
mkdir -p "$STAGE/mirror/.git"
echo '[core]' > "$STAGE/mirror/.git/config"
snapshot
publish 1.0.0
[[ "$STATUS" -eq 4 && -z "$(calls)" && "$OUT" == *"mirror/.git"* ]] && unchanged \
    && ok "a staged mirror/.git: exit 4, no writes, before any gh call" \
    || bad "a staged mirror/.git exited $STATUS with calls [$(calls)]: $OUT"

new_case stage-dotfile
mkdir -p "$STAGE/mirror/Sources/.build"
echo x > "$STAGE/mirror/Sources/.build/x"
snapshot
publish 1.0.0
[[ "$STATUS" -eq 4 && -z "$(calls)" && "$OUT" == *"hidden path component"* ]] && unchanged \
    && ok "a hidden path deeper in the staged mirror: exit 4, no writes" \
    || bad "a staged mirror/Sources/.build exited $STATUS with calls [$(calls)]: $OUT"

for case_ in "symlink:/escape: symlink" "absolute:/abs: absolute path" "parent:/escaped: parent directory reference"; do
    kind="${case_%%:*}" reason="${case_#*:}"
    new_case "zip-$kind"
    hostile_zip "$STAGE" "$kind"
    snapshot
    publish 1.0.0
    [[ "$STATUS" -eq 4 && -z "$(calls)" && "$OUT" == *"$reason"* && ! -e "$C/escaped" && ! -e "$C/runner/escaped" ]] && unchanged \
        && ok "the $kind zip entry: exit 4 before unzipping, no writes" \
        || bad "the $kind zip entry exited $STATUS with calls [$(calls)]: $OUT"
done

new_case published-same
cp "$STAGE/$ASSET" "$C/published.zip"
mkdir -p "$STATE/assets" && cp "$STAGE/$ASSET" "$STATE/assets/7"
echo '[{"id": 6, "tag_name": "1.0.0", "target_commitish": "'"$(main_sha)"'", "draft": false, "assets": [{"id": 7, "name": "coproduct_ffi_uniffiFFI.xcframework.zip"}]}]' > "$STATE/releases.json"
snapshot
publish 1.0.0
[[ "$STATUS" -eq 0 && "$OUT" == *$'already-published\n'* ]] && ok "already published with the same checksum exits 0" \
    || bad "already published with the same checksum exited $STATUS: $OUT"
[[ "$(calls)" == "immutable list download 7" ]] && unchanged && ok "already published with the same checksum writes nothing" \
    || bad "already published with the same checksum made calls [$(calls)]"

new_case published-other
mkdir -p "$STATE/assets" && echo "another build" > "$STATE/assets/7"
echo '[{"id": 6, "tag_name": "1.0.0", "target_commitish": "'"$(main_sha)"'", "draft": false, "assets": [{"id": 7, "name": "coproduct_ffi_uniffiFFI.xcframework.zip"}]}]' > "$STATE/releases.json"
snapshot
publish 1.0.0
[[ "$STATUS" -eq 3 ]] && unchanged && no_write_calls && ok "already published with a different checksum exits 3, no writes" \
    || bad "already published with a different checksum exited $STATUS with calls [$(calls)]"

new_case stray-tag
tgit --git-dir="$BARE" tag 1.0.0 "$(main_sha)"
snapshot
publish 1.0.0
[[ "$STATUS" -eq 3 ]] && unchanged && no_write_calls && ok "a 1.0.0 tag with no published release exits 3, no writes" \
    || bad "a stray tag exited $STATUS with calls [$(calls)]"

# --- re-runs -----------------------------------------------------------------
new_case rerun-after-push
touch "$STATE/fail-create"
publish 1.0.0
first_status=$STATUS
pushed="$(main_sha)"
rm "$STATE/fail-create"
: > "$STATE/calls.log"
publish 1.0.0
if [[ "$first_status" -eq 1 && "$STATUS" -eq 0 ]]; then
    [[ "$(main_sha)" == "$pushed" ]] && ! grep -q '^push ' "$STATE/calls.log" \
        && ok "re-run after push skips the commit" || bad "the re-run pushed again: [$(calls)]"
    check_published rerun-after-push
else
    bad "the failed run exited $first_status and the re-run $STATUS: $OUT"
fi

new_case rerun-draft
touch "$STATE/fail-upload"
publish 1.0.0
first_status=$STATUS
stale="$(jq -r '.[] | select(.draft) | .id' "$STATE/releases.json")"
rm "$STATE/fail-upload"
: > "$STATE/calls.log"
publish 1.0.0
if [[ "$first_status" -eq 1 && -n "$stale" && "$STATUS" -eq 0 ]]; then
    [[ "$(calls)" == "immutable list setup-git list delete $stale create upload "* ]] \
        && ok "re-run with a draft deletes and recreates it" || bad "the draft re-run made calls [$(calls)]"
    check_published rerun-draft
else
    bad "the upload failure exited $first_status, left draft [$stale], and the re-run exited $STATUS: $OUT"
fi

new_case two-drafts
echo '[
  {"id": 10, "tag_name": "1.0.0", "draft": true, "assets": []},
  {"id": 11, "tag_name": "0.9.9", "draft": true, "assets": []},
  {"id": 12, "tag_name": "1.0.0", "draft": true, "assets": [{"id": 13, "name": "coproduct_ffi_uniffiFFI.xcframework.zip"}]}
]' > "$STATE/releases.json"
publish 1.0.0
if [[ "$STATUS" -eq 0 ]]; then
    [[ "$(calls)" == *"list delete 10 delete 12 create "* ]] && ok "two leftover drafts are both deleted before the new draft" \
        || bad "two leftover drafts made calls [$(calls)]"
    [[ "$(jq '[.[] | select(.id == 11)] | length' "$STATE/releases.json")" == 1 ]] \
        && ok "a draft for another version is left alone" || bad "the 0.9.9 draft was deleted"
    check_published two-drafts
else
    bad "two leftover drafts exited $STATUS: $OUT"
fi

new_case corrupt-readback
touch "$STATE/corrupt-download"
publish 1.0.0
[[ "$STATUS" -eq 1 ]] && ! grep -q '^publish ' "$STATE/calls.log" \
    && [[ "$(jq -r '.[] | select(.tag_name == "1.0.0") | .draft' "$STATE/releases.json")" == true ]] \
    && ok "an asset that reads back wrong is never published" || bad "a corrupt read-back exited $STATUS with calls [$(calls)]"

# --- the mirror commit -------------------------------------------------------
new_case empty-mirror empty
publish 1.0.0
if [[ "$STATUS" -eq 0 ]]; then
    [[ "$(tgit --git-dir="$BARE" rev-list --count refs/heads/main)" == 1 ]] \
        && ok "first publish to an empty mirror makes one orphan commit on main" \
        || bad "the empty mirror's main has $(tgit --git-dir="$BARE" rev-list --count refs/heads/main) commits"
    check_published empty-mirror
else
    bad "first publish to an empty mirror exited $STATUS: $OUT"
fi

new_case new-source
publish 1.0.0 "$OTHER_SOURCE"
other_commit="$(main_sha)"
# Clearing the published release stands in for a run whose publish failed
# after the push, so the next run reaches the commit step again
echo '[]' > "$STATE/releases.json"
tgit --git-dir="$BARE" tag -d 1.0.0 >/dev/null
: > "$STATE/calls.log"
publish 1.0.0
if [[ "$STATUS" -eq 0 ]]; then
    [[ "$(main_sha)" != "$other_commit" \
        && "$(tgit --git-dir="$BARE" rev-parse "$(main_sha)^")" == "$other_commit" \
        && "$(tgit --git-dir="$BARE" rev-parse "$(main_sha)^{tree}")" == "$(tgit --git-dir="$BARE" rev-parse "$other_commit^{tree}")" ]] \
        && ok "tree equal but a different Source-Commit makes a new commit" \
        || bad "an equal tree with another Source-Commit did not make a new child commit"
    check_published new-source
else
    bad "the second Source-Commit exited $STATUS: $OUT"
fi

# --- pushes ------------------------------------------------------------------
new_case never-forced
touch "$STATE/race-push"
publish 1.0.0
racer="$(main_sha)"
if [[ -e "$STATE/race-failed" || -e "$STATE/race-push" ]]; then
    bad "the concurrent commit never landed, so the race proves nothing"
elif [[ "$STATUS" -eq 1 &&"$(tgit --git-dir="$BARE" log -1 --format=%s "$racer")" == racer ]] && no_write_calls; then
    ok "push is never forced: a concurrent commit on main survives and nothing is released"
else
    bad "the raced push exited $STATUS, main is $(tgit --git-dir="$BARE" log -1 --format=%s "$racer"), calls [$(calls)]"
fi
pushes="$(cat "$T"/*/state/push-args.log)"
forced="$(grep -E -- '(^| )(-f|--force[a-z-]*|\+[^ ]*)( |$)' <<<"$pushes" || true)"
other="$(grep -vxE -- '-C [^ ]+ push --quiet origin HEAD:refs/heads/main' <<<"$pushes" || true)"
[[ -n "$pushes" && -z "$forced" && -z "$other" ]] \
    && ok "every push is exactly origin HEAD:refs/heads/main with no force" || bad "pushes were [$pushes]"

if [[ "$fail" -ne 0 ]]; then
    echo "publish-mirror.test: FAIL" >&2
    exit 1
fi
echo "publish-mirror.test: PASS"
