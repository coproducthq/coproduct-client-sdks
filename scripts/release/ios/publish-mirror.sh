#!/usr/bin/env bash
# Publish one staged iOS release to the read-only mirror. A published mirror
# tag and its asset can never change, so every check that could refuse runs
# before the first write, and a re-run after any partial failure either
# finishes the same release or stops without moving anything
#
# Usage: publish-mirror.sh [--check-only] <stage-dir> <version>
#   <stage-dir>   is what stage-mirror.sh wrote
#   <version>     the plain X.Y.Z the mirror tags
#   --check-only  runs every refusal that needs no write, the stage checks,
#                 the immutable releases check, an existing published
#                 release, and a stray tag, then exits 0 without writing
#                 anything, so a caller can attest the asset only once the
#                 stage is known to publish
#
# Environment:
#   GH_TOKEN       an App token for the mirror with contents write and
#                  administration read
#   SOURCE_COMMIT  the monorepo commit the release was built from
#   RUNNER_TEMP    where the mirror is cloned, default TMPDIR
#
# Exit codes, where 2, 3, 4, and 5 need a person and a retry can't help:
#   0  published, or already published with the same asset
#   1  a step failed, and a re-run may succeed
#   2  usage
#   3  the mirror already holds X.Y.Z with another asset, or a stray X.Y.Z tag
#   4  the stage is not version X.Y.Z, or holds an unsafe path
#   5  immutable releases is off on the mirror
#
# On success stdout carries mirror-commit=, release-url=, then published or
# already-published, and last COPRODUCT_IOS_PUBLISH_STATUS pass=true. With
# --check-only it carries already-published when the mirror holds this exact
# asset, and last COPRODUCT_IOS_PUBLISH_CHECK_STATUS pass=true
set -euo pipefail

usage="usage: $0 [--check-only] <stage-dir> <version>"
CHECK_ONLY=false
if [[ "${1:-}" == --check-only ]]; then
    CHECK_ONLY=true
    shift
fi
STAGE="${1:?$usage}"
VERSION="${2:?$usage}"
: "${GH_TOKEN:?must be an App token for the mirror}"
: "${SOURCE_COMMIT:?must be the monorepo commit the release was built from}"

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)"
MANIFEST="$REPO_ROOT/scripts/release/ios/manifest.mjs"
REPO=coproducthq/coproduct-ios-sdk
REMOTE="https://github.com/$REPO.git"
FW=coproduct_ffi_uniffiFFI
ASSET="$FW.xcframework.zip"
ZIP="$STAGE/$ASSET"
AUTHOR_NAME='coproduct-sdk-release[bot]'
AUTHOR_EMAIL='coproduct-sdk-release[bot]@users.noreply.github.com'

say() { echo "publish-mirror: $*" >&2; }
fail() { say "FAIL, $*"; exit 1; }
refuse() {
    local code="$1"
    shift
    say "REFUSED (exit $code), $*"
    exit "$code"
}

[[ "$VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || { say "version is '$VERSION', expected X.Y.Z"; exit 2; }
[[ "$SOURCE_COMMIT" =~ ^[0-9a-f]{40}$ ]] || { say "SOURCE_COMMIT is '$SOURCE_COMMIT', expected 40 hex"; exit 2; }
TAG="ios-v$VERSION"

WORK="$(mktemp -d "${RUNNER_TEMP:-${TMPDIR:-/tmp}}/coproduct-ios-publish.XXXXXX")"
trap 'rm -rf "$WORK"; echo "publish-mirror time: ${SECONDS}s" >&2' EXIT

sha256() {
    if command -v sha256sum >/dev/null 2>&1; then
        sha256sum "$1" | awk '{print $1}'
    else
        shasum -a 256 "$1" | awk '{print $1}'
    fi
}

# --- 0. the stage is this version, before anything is asked or written ------
for need in "$STAGE/mirror/Package.swift" "$ZIP" "$STAGE/checksum"; do
    [[ -f "$need" ]] || refuse 4 "the stage has no $need"
done

# The mirror tree is copied over the clone, so a .git in it would replace the
# clone's own. No staged part starts with a dot, so any such path is refused
if [[ -e "$STAGE/mirror/.git" || -L "$STAGE/mirror/.git" ]]; then
    refuse 4 "the staged mirror holds mirror/.git"
fi
hidden="$(find "$STAGE/mirror" -mindepth 1 -name '.*' -print)" || refuse 4 "could not list the staged mirror"
if [[ -n "$hidden" ]]; then
    refuse 4 "the staged mirror holds a hidden path component:
$(printf '%s\n' "$hidden" | sed "s|^$STAGE/|  |")"
fi
CHECKSUM="$(tr -d '[:space:]' < "$STAGE/checksum")"
[[ "$CHECKSUM" =~ ^[0-9a-f]{64}$ ]] || refuse 4 "the stage checksum is '$CHECKSUM'"
[[ "$(sha256 "$ZIP")" == "$CHECKSUM" ]] || refuse 4 "the staged zip's SHA-256 is not the stage checksum $CHECKSUM"
node "$MANIFEST" check "$STAGE/mirror/Package.swift" --version "$VERSION" --zip "$ZIP" \
    || refuse 4 "the staged Package.swift is not the manifest for $VERSION and this zip"

# Unzipping is what a hostile entry exploits, so the listing is read first.
# The long listing gives each entry's type and the short one its name, in the
# same order, between the long listing's two header lines and its totals line
zip_names="$(LC_ALL=C unzip -Z1 "$ZIP")" || refuse 4 "the staged zip can't be listed"
zip_long="$(LC_ALL=C unzip -Zs "$ZIP" | sed '1,2d;$d')" || refuse 4 "the staged zip can't be listed"
[[ "$(printf '%s\n' "$zip_names" | wc -l)" -eq "$(printf '%s\n' "$zip_long" | wc -l)" ]] \
    || refuse 4 "the long and short listings of the staged zip disagree on the entry count"
zip_problems=""
while IFS= read -r long <&3 && IFS= read -r name <&4; do
    case "${long:0:1}" in
        -|d) ;;
        l) zip_problems="$zip_problems
  $name: symlink" ;;
        *) zip_problems="$zip_problems
  $name: not a plain file or directory" ;;
    esac
    case "$name" in
        /*) zip_problems="$zip_problems
  $name: absolute path" ;;
    esac
    case "/$name/" in
        */../*) zip_problems="$zip_problems
  $name: parent directory reference" ;;
    esac
done 3<<<"$zip_long" 4<<<"$zip_names"
[[ -z "$zip_problems" ]] || refuse 4 "the staged zip holds unsafe entries:$zip_problems"

# The release build writes each framework's Info.plist as XML, so a plain
# text match reads the version on any platform
unzip -q "$ZIP" -d "$WORK/unzipped" || refuse 4 "the staged zip does not unzip"
plists=()
while IFS= read -r -d '' plist; do
    plists+=("$plist")
done < <(find "$WORK/unzipped" -path '*/__MACOSX' -prune -o \
    -path "*/$FW.xcframework/*/$FW.framework/Info.plist" -type f -print0)
[[ "${#plists[@]}" -gt 0 ]] || refuse 4 "the staged zip holds no $FW.framework/Info.plist"
for plist in "${plists[@]}"; do
    [[ "$(head -c 6 "$plist")" != bplist ]] || refuse 4 "${plist#"$WORK/unzipped/"} is a binary plist, expected XML"
    shipped="$(tr -d '\r\n' < "$plist" \
        | sed -nE 's|.*<key>CFBundleShortVersionString</key>[[:space:]]*<string>([^<]*)</string>.*|\1|p')"
    [[ "$shipped" == "$VERSION" ]] \
        || refuse 4 "${plist#"$WORK/unzipped/"} has CFBundleShortVersionString '$shipped', expected $VERSION"
done
say "the stage is $VERSION with checksum $CHECKSUM"

# --- 1. immutable releases ---------------------------------------------------
# GitHub answers 404 when the setting is off. A missing repository or a token
# without administration read also gives 404, and each needs a person too
if ! immutable="$(gh api "repos/$REPO/immutable-releases" 2>"$WORK/immutable.err")"; then
    cat "$WORK/immutable.err" >&2
    if grep -q '(HTTP 404)' "$WORK/immutable.err"; then
        refuse 5 "immutable releases is off on $REPO, or the token can't read the setting"
    fi
    fail "could not read the mirror's immutable releases setting"
fi
jq -e 'type == "object"' <<<"$immutable" >/dev/null 2>&1 || fail "the immutable releases answer is not an object: $immutable"
[[ "$(jq -r '.enabled == true' <<<"$immutable")" == true ]] \
    || refuse 5 "immutable releases is off on $REPO, so a published tag could still move"

# --- 2. an existing published release ----------------------------------------
# The list includes drafts, which GET /releases/tags/{tag} never returns
list_releases() {
    gh api --paginate "repos/$REPO/releases?per_page=100" \
        | jq -s 'map(if type == "array" then .[] else error("a releases page is not a list") end)'
}

# download <asset id> <file>
download() {
    [[ "$1" =~ ^[0-9]+$ ]] || fail "asset id '$1' is not a number"
    gh api -H 'Accept: application/octet-stream' "repos/$REPO/releases/assets/$1" > "$2"
}

published_of() { jq -c --arg v "$VERSION" '[.[] | select(.tag_name == $v and .draft == false)]'; }

releases="$(list_releases)" || fail "could not list the mirror's releases"
published="$(published_of <<<"$releases")"
case "$(jq length <<<"$published")" in
    0) ;;
    1)
        assets="$(jq -c --arg a "$ASSET" '[.[0].assets[]? | select(.name == $a)]' <<<"$published")"
        [[ "$(jq length <<<"$assets")" == 1 ]] || refuse 3 "the published release $VERSION does not hold exactly one $ASSET"
        download "$(jq -r '.[0].id' <<<"$assets")" "$WORK/published.zip" || fail "could not download the published $ASSET"
        got="$(sha256 "$WORK/published.zip")"
        [[ "$got" == "$CHECKSUM" ]] \
            || refuse 3 "mismatch: the published release $VERSION's asset is $got, but the stage is $CHECKSUM"
        if [[ "$CHECK_ONLY" == true ]]; then
            say "check only: the mirror already holds $VERSION with exactly this asset, and nothing was written"
            echo "already-published"
            echo "COPRODUCT_IOS_PUBLISH_CHECK_STATUS pass=true"
            exit 0
        fi
        echo "mirror-commit=$(jq -r '.[0].target_commitish' <<<"$published")"
        echo "release-url=https://github.com/$REPO/releases/tag/$VERSION"
        echo "already-published"
        echo "COPRODUCT_IOS_PUBLISH_STATUS pass=true"
        exit 0
        ;;
    *) refuse 3 "the mirror lists more than one published release $VERSION" ;;
esac

# --- 3. the mirror commit ----------------------------------------------------
# git authenticates through gh's credential helper, written to a config file
# that lives and dies with this run, so the token is never in a url or config
export GIT_CONFIG_GLOBAL="$WORK/gitconfig"
: > "$GIT_CONFIG_GLOBAL"
gh auth setup-git --hostname github.com || fail "gh auth setup-git failed"

# Publishing a release creates its tag, so a tag with no published release
# was made some other way, and a release would silently adopt it
refuse_stray_tag() { # refs
    if awk -v t="refs/tags/$VERSION" '$2 == t || $2 == t "^{}" { found = 1 } END { exit !found }' <<<"$1"; then
        refuse 3 "the mirror has a $VERSION tag but no published release $VERSION"
    fi
}

# The check reads the refs without a clone, and the publish checks them
# again from its clone
if [[ "$CHECK_ONLY" == true ]]; then
    # From the work directory, so no repository around the caller is read
    remote_refs="$(git -C "$WORK" ls-remote "$REMOTE")" || fail "could not list the mirror's refs"
    refuse_stray_tag "$remote_refs"
    say "check only: the stage and the mirror pass every check that needs no write, and nothing was written"
    echo "COPRODUCT_IOS_PUBLISH_CHECK_STATUS pass=true"
    exit 0
fi

CLONE="$WORK/mirror"
git clone --quiet "$REMOTE" "$CLONE" || fail "could not clone $REMOTE"
remote_refs="$(git -C "$CLONE" ls-remote origin)" || fail "could not list the mirror's refs"
refuse_stray_tag "$remote_refs"

main_sha="$(awk '$2 == "refs/heads/main" { print $1 }' <<<"$remote_refs")"
if [[ -z "$main_sha" ]]; then
    [[ -z "$remote_refs" ]] || fail "the mirror has refs but no main branch"
    # HEAD is unborn, so the commit below has no parent
    say "the mirror is empty, so this is its first commit"
else
    git -C "$CLONE" checkout --quiet -B main origin/main
    [[ "$(git -C "$CLONE" rev-parse HEAD)" == "$main_sha" ]] || fail "the clone's main is not the mirror's main $main_sha"
fi

find "$CLONE" -mindepth 1 -maxdepth 1 ! -name .git -exec rm -rf {} +
cp -R "$STAGE/mirror/." "$CLONE/"
git -C "$CLONE" add --all --force
tree="$(git -C "$CLONE" write-tree)"
trailers="Source-Commit: $SOURCE_COMMIT"$'\n'"Source-Tag: $TAG"

if [[ -n "$main_sha" && "$tree" == "$(git -C "$CLONE" rev-parse 'HEAD^{tree}')" \
    && "$(git -C "$CLONE" log -1 --format=%B | git -C "$CLONE" interpret-trailers --parse)" == "$trailers" ]]; then
    say "main already holds this release at $main_sha, so nothing is committed"
else
    git -C "$CLONE" -c user.name="$AUTHOR_NAME" -c user.email="$AUTHOR_EMAIL" -c commit.gpgsign=false \
        commit --quiet --allow-empty --no-verify -m "Release $VERSION" -m "$trailers"
    # A fast-forward only, so a commit that landed on main since the clone
    # rejects this push rather than being overwritten
    git -C "$CLONE" push --quiet origin HEAD:refs/heads/main \
        || fail "the push to main was rejected, and a re-run starts again from the mirror's main"
fi
MIRROR_SHA="$(git -C "$CLONE" rev-parse HEAD)"
say "mirror commit $MIRROR_SHA"

# --- 4. a fresh draft with the asset ------------------------------------------
releases="$(list_releases)" || fail "could not list the mirror's releases"
[[ "$(published_of <<<"$releases" | jq length)" == 0 ]] \
    || fail "a published release $VERSION appeared during this run, and a re-run checks it"
while IFS= read -r stale; do
    [[ -n "$stale" ]] || continue
    [[ "$stale" =~ ^[0-9]+$ ]] || fail "draft id '$stale' is not a number"
    say "deleting the leftover draft $stale"
    gh api -X DELETE "repos/$REPO/releases/$stale" >/dev/null || fail "could not delete the leftover draft $stale"
done < <(jq -r --arg v "$VERSION" '.[] | select(.draft == true and .tag_name == $v) | .id' <<<"$releases")

created="$(gh api -X POST "repos/$REPO/releases" \
    -f tag_name="$VERSION" -f target_commitish="$MIRROR_SHA" -f name="$VERSION" \
    -f body="Coproduct iOS SDK $VERSION, built from coproducthq/coproduct-client-sdks at $SOURCE_COMMIT." \
    -F draft=true)" || fail "could not create the draft release"
RELEASE_ID="$(jq -r '.id' <<<"$created")"
[[ "$RELEASE_ID" =~ ^[0-9]+$ ]] || fail "the new draft has no id: $created"
[[ "$(jq -r --arg v "$VERSION" --arg sha "$MIRROR_SHA" \
    '.draft == true and .tag_name == $v and .target_commitish == $sha' <<<"$created")" == true ]] \
    || fail "the new draft is not a draft of $VERSION at $MIRROR_SHA: $created"

uploaded="$(gh api -X POST "https://uploads.github.com/repos/$REPO/releases/$RELEASE_ID/assets?name=$ASSET" \
    -H 'Content-Type: application/zip' --input "$ZIP")" || fail "could not upload $ASSET"
size="$(wc -c < "$ZIP" | tr -d ' ')"
[[ "$(jq -r --arg a "$ASSET" --argjson size "$size" '.name == $a and .size == $size' <<<"$uploaded")" == true ]] \
    || fail "the uploaded asset is not $ASSET of $size bytes: $uploaded"

download "$(jq -r '.id' <<<"$uploaded")" "$WORK/readback.zip" || fail "could not download the uploaded $ASSET"
readback="$(sha256 "$WORK/readback.zip")"
[[ "$readback" == "$CHECKSUM" ]] \
    || fail "the uploaded asset reads back as $readback, not $CHECKSUM, and a re-run replaces the draft"

# --- 5. publish --------------------------------------------------------------
released="$(gh api -X PATCH "repos/$REPO/releases/$RELEASE_ID" -F draft=false)" || fail "could not publish the draft"
[[ "$(jq -r --arg v "$VERSION" '.draft == false and .tag_name == $v' <<<"$released")" == true ]] \
    || fail "the release did not come back published: $released"

echo "mirror-commit=$MIRROR_SHA"
echo "release-url=https://github.com/$REPO/releases/tag/$VERSION"
echo "published"
echo "COPRODUCT_IOS_PUBLISH_STATUS pass=true"
