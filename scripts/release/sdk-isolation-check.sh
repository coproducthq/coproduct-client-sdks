#!/usr/bin/env bash
# Proves an iOS change leaves the React Native and Flutter release setup alone.
# It compares the PR's head with its base, offline: the release config and
# manifest outside their sdks/ios entries, publish.yml, publish-flutter.yml,
# and the React Native and Flutter dispatch steps of release-please.yml
#
#   HEAD_REF=<PR head branch> sdk-isolation-check.sh <base-sha>
#
# It applies only when the PR changes an iOS path, so React Native and Flutter
# PRs never wait on it. release-please.yml alone does not make it apply. Its
# refuse step may change, and comments never count, because the steps are
# compared as parsed YAML. A release-please branch is skipped
set -euo pipefail

usage="usage: HEAD_REF=<branch> $0 <base-sha>"
base="${1:?$usage}"
: "${HEAD_REF:?set HEAD_REF to the PR head branch name. $usage}"
cd "$(git rev-parse --show-toplevel)"

config=.github/release-please-config.json
manifest=.github/.release-please-manifest.json
rp=.github/workflows/release-please.yml

if [[ "$HEAD_REF" == release-please--branches--* ]]; then
    echo "SDK isolation: $HEAD_REF is a release PR branch, so the check does not apply"
    exit 0
fi

scratch=$(mktemp -d)
trap 'rm -rf "$scratch"' EXIT

# Writes a file as it is at a revision, or an empty file when it is missing
at() {
    git show "$1:$2" > "$3" 2>/dev/null || : > "$3"
}

# Prints a jq filter of a file, sorted, or the word invalid
json() {
    jq -S "$2" "$1" 2>/dev/null || echo invalid
}

for side in base head; do
    rev=$base
    [ "$side" = head ] && rev=HEAD
    at "$rev" "$config" "$scratch/$side-config.json"
    at "$rev" "$manifest" "$scratch/$side-manifest.json"
    at "$rev" "$rp" "$scratch/$side-rp.yml"
done

# Whether the PR changes iOS: a path under sdks/ios/ or scripts/release/ios/,
# or the sdks/ios entry of the config or manifest. publish-ios.yml alone does
# not count, so a workflow change shared by every SDK, such as an action bump,
# is not held to it. An entry that cannot be read on one side does not count
changed=$(git diff --no-renames --name-only "$base" HEAD)
ios=no
if printf '%s\n' "$changed" | grep -qE '^(sdks/ios/|scripts/release/ios/)'; then
    ios=yes
fi
for pair in 'config:.packages["sdks/ios"]' 'manifest:.["sdks/ios"]'; do
    file=${pair%%:*}
    filter=${pair#*:}
    b=$(json "$scratch/base-$file.json" "$filter")
    h=$(json "$scratch/head-$file.json" "$filter")
    if [ "$b" != invalid ] && [ "$h" != invalid ] && [ "$b" != "$h" ]; then
        ios=yes
    fi
done
if [ "$ios" = no ]; then
    echo "SDK isolation: this PR changes no iOS path, so the check does not apply"
    exit 0
fi

problems=()

same_json() {
    local file=$1 filter=$2 what=$3
    if [ "$(json "$scratch/base-$file.json" "$filter")" != "$(json "$scratch/head-$file.json" "$filter")" ]; then
        problems+=("$what changed")
    fi
}
same_json config 'del(.packages)' "the top-level settings of $config"
for pkg in sdks/react-native/coproduct sdks/flutter/coproduct; do
    same_json config ".packages[\"$pkg\"]" "the $pkg entry of $config"
    same_json manifest ".[\"$pkg\"]" "the $pkg entry of $manifest"
done

for wf in .github/workflows/publish.yml .github/workflows/publish-flutter.yml; do
    if ! git diff --quiet --exit-code "$base" HEAD -- "$wf"; then
        problems+=("$wf changed")
    fi
done

# Each guarded step is found by its id or name in any job and compared as
# parsed YAML. A step missing from both sides means this check is stale
if ! steps=$(ruby -ryaml -rjson -e '
    load = lambda do |path|
      src = File.read(path)
      wf = src.strip.empty? ? {} : YAML.safe_load(src, aliases: true)
      wf = {} unless wf.is_a?(Hash)
      (wf["jobs"] || {}).values.flat_map { |j| (j.is_a?(Hash) && j["steps"]) || [] }
    end
    base, head = load.(ARGV[0]), load.(ARGV[1])
    [
      ["id", "dispatch-token"],
      ["name", "Start publish.yml on the release tag"],
      ["id", "flutter-dispatch-token"],
      ["name", "Start publish-flutter.yml on the release tag"],
    ].each do |key, value|
      b = base.select { |s| s.is_a?(Hash) && s[key] == value }
      h = head.select { |s| s.is_a?(Hash) && s[key] == value }
      if b.empty?
        puts "the base release-please.yml has no step with #{key} #{value}, so sdk-isolation-check.sh no longer guards it. Update the step list in sdk-isolation-check.sh"
      elsif b.to_json != h.to_json
        puts "the release-please.yml step with #{key} #{value} changed"
      end
    end
' "$scratch/base-rp.yml" "$scratch/head-rp.yml" 2>&1); then
    problems+=("$rp could not be read: $steps")
elif [ -n "$steps" ]; then
    while IFS= read -r line; do problems+=("$line"); done <<< "$steps"
fi

if [ "${#problems[@]}" -gt 0 ]; then
    echo "SDK isolation: this iOS PR changes the React Native or Flutter release setup:" >&2
    for p in "${problems[@]}"; do echo "  - $p" >&2; done
    echo "Fix: move the React Native or Flutter change to its own PR, so an iOS change never alters how those SDKs release." >&2
    exit 1
fi
echo "SDK isolation: this iOS PR leaves the React Native and Flutter release setup unchanged"
echo "COPRODUCT_RELEASE_ISOLATION_STATUS pass=true"
