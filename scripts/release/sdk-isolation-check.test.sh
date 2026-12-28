#!/usr/bin/env bash
# Tests sdk-isolation-check.sh against scratch repositories. Needs only git,
# jq, and ruby, so it runs on Linux
set -uo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
script="$here/sdk-isolation-check.sh"
real_rp="$(cd "$here/../.." && pwd)/.github/workflows/release-please.yml"
fails=0
pass() { echo "ok   $1"; }
fail() { echo "FAIL $1"; fails=$((fails + 1)); }
g() { git -c user.name=t -c user.email=t@example.com "$@"; }
scratch=$(mktemp -d)
trap 'rm -rf "$scratch"' EXIT

# A small release-please.yml with the four React Native and Flutter steps the
# check guards, the refuse step it lets change, and comments it ignores
write_rp() {
  cat > .github/workflows/release-please.yml <<'EOF'
name: Release Please
on:
  push:
    branches: [main]
jobs:
  release-please:
    runs-on: ubuntu-24.04
    steps:
      - id: rp
        uses: googleapis/release-please-action@45996ed1f6d02564a971a2fa1b5860e934307cf7
      # React Native token
      - id: dispatch-token
        if: always() && steps.rp.outputs['sdks/react-native/coproduct--release_created'] == 'true'
        uses: actions/create-github-app-token@64ab729a6294000f5aa4a4bc0b73d1f32bc45510
      - name: Start publish.yml on the release tag
        run: |
          gh api -X POST "repos/$GITHUB_REPOSITORY/actions/workflows/publish.yml/dispatches"
      - id: flutter-dispatch-token
        if: always() && steps.rp.outputs['sdks/flutter/coproduct--release_created'] == 'true'
        uses: actions/create-github-app-token@64ab729a6294000f5aa4a4bc0b73d1f32bc45510
      - name: Start publish-flutter.yml on the release tag
        run: |
          gh api -X POST "repos/$GITHUB_REPOSITORY/actions/workflows/publish-flutter.yml/dispatches"
      - name: Refuse a manual tag no publish workflow takes
        if: github.event_name == 'workflow_dispatch' && !startsWith(inputs.tag, 'react-native-v') && !startsWith(inputs.tag, 'flutter-v')
        run: exit 1
EOF
}

setup() {
  repo="$scratch/repo$((++n))"
  mkdir -p "$repo"
  cd "$repo" || exit 1
  git init -q -b main
  mkdir -p .github/workflows sdks/ios sdks/react-native/coproduct sdks/flutter/coproduct scripts/release/ios
  cat > .github/release-please-config.json <<'EOF'
{
  "draft": true,
  "packages": {
    "sdks/react-native/coproduct": { "release-type": "node", "component": "react-native" },
    "sdks/flutter/coproduct": { "release-type": "dart", "component": "flutter" }
  }
}
EOF
  cat > .github/.release-please-manifest.json <<'EOF'
{
  "sdks/react-native/coproduct": "1.3.0",
  "sdks/flutter/coproduct": "1.5.1"
}
EOF
  echo 'name: Publish React Native' > .github/workflows/publish.yml
  echo 'name: Publish Flutter' > .github/workflows/publish-flutter.yml
  echo 'name: Publish iOS' > .github/workflows/publish-ios.yml
  if [ "${1:-}" = real ]; then cp "$real_rp" .github/workflows/release-please.yml; else write_rp; fi
  echo 'swift' > sdks/ios/a.swift
  echo 'ts' > sdks/react-native/coproduct/a.ts
  g add -A && g commit -qm base
  base=$(git rev-parse HEAD)
}

commit() { g add -A && g commit -qm change; }

# Edits a file in place with ruby and fails the test run if nothing changed,
# so a mutation that misses its target never reads as a passing guard
edit() {
  local file=$1 from=$2 to=$3 before
  before=$(cat "$file")
  # shellcheck disable=SC2016
  FROM="$from" TO="$to" ruby -i -pe '$_ = $_.sub(ENV["FROM"], ENV["TO"])' "$file"
  if [ "$before" = "$(cat "$file")" ]; then
    echo "FAIL the test edit of $file did not apply: $from"
    exit 1
  fi
}

jq_edit() {
  local file=$1 filter=$2 tmp
  tmp=$(mktemp)
  jq "$filter" "$file" > "$tmp" && mv "$tmp" "$file"
}

run_check() { HEAD_REF=${HEAD_REF_FOR_TEST:-feat/x} "$script" "$base" > "$scratch/out.txt" 2>&1; }

expect_pass() {
  local name=$1 want=$2
  if run_check && grep -qF "$want" "$scratch/out.txt"; then pass "$name"; else fail "$name"; cat "$scratch/out.txt"; fi
}

expect_fail() {
  local name=$1 want=$2
  if ! run_check && grep -qF "$want" "$scratch/out.txt"; then pass "$name"; else fail "$name"; cat "$scratch/out.txt"; fi
}

n=0

# When it applies
setup; echo 'ts2' >> sdks/react-native/coproduct/a.ts; echo 'changed: true' >> .github/workflows/publish.yml; commit
expect_pass 'a React Native PR that edits publish.yml is not checked' 'does not apply'

setup; edit .github/workflows/release-please.yml 'publish.yml/dispatches"' 'publish.yml/dispatches" -f ref=main'; commit
expect_pass 'a PR that edits only release-please.yml is not checked' 'does not apply'

setup; echo 'swift2' >> sdks/ios/a.swift; echo 'changed: true' >> .github/workflows/publish.yml; commit
expect_fail 'an iOS source change is checked' '.github/workflows/publish.yml changed'

setup; echo 'x' > scripts/release/ios/new.sh; echo 'changed: true' >> .github/workflows/publish-flutter.yml; commit
expect_fail 'an iOS release script change is checked' '.github/workflows/publish-flutter.yml changed'

# A workflow change across all three SDKs, such as an action bump, is not an
# iOS change, so publish-ios.yml alone never makes the check apply
setup; echo 'on: push' >> .github/workflows/publish-ios.yml; echo 'changed: true' >> .github/workflows/publish.yml; echo 'changed: true' >> .github/workflows/publish-flutter.yml; commit
expect_pass 'a PR that edits publish.yml, publish-flutter.yml, and publish-ios.yml together is not checked' 'does not apply'

setup; jq_edit .github/release-please-config.json '.packages["sdks/ios"] = {"release-type": "simple", "component": "ios"} | .packages["sdks/react-native/coproduct"].draft = false'; commit
expect_fail 'adding sdks/ios to the release config is checked' 'the sdks/react-native/coproduct entry of .github/release-please-config.json changed'

setup; jq_edit .github/.release-please-manifest.json '.["sdks/ios"] = "1.0.0"'; echo 'changed: true' >> .github/workflows/publish-flutter.yml; commit
expect_fail 'adding sdks/ios to the manifest is checked' '.github/workflows/publish-flutter.yml changed'

setup; jq_edit .github/release-please-config.json '.packages["sdks/ios"] = {"release-type": "simple", "component": "ios"}'; jq_edit .github/.release-please-manifest.json '.["sdks/ios"] = "1.0.0"'; commit
expect_pass 'adding only the sdks/ios entries passes' 'leaves the React Native and Flutter release setup unchanged'

HEAD_REF_FOR_TEST=release-please--branches--main--components--ios
setup; echo 'swift2' >> sdks/ios/a.swift; echo 'changed: true' >> .github/workflows/publish.yml; commit
expect_pass 'a release-please branch is skipped' 'release PR branch'
unset HEAD_REF_FOR_TEST

# What it allows on an iOS PR
setup; echo 'swift2' >> sdks/ios/a.swift; commit
expect_pass 'an iOS PR that touches nothing shared passes' 'leaves the React Native and Flutter release setup unchanged'

setup; echo 'swift2' >> sdks/ios/a.swift
edit .github/workflows/release-please.yml "&& !startsWith(inputs.tag, 'flutter-v')" "&& !startsWith(inputs.tag, 'flutter-v') && !startsWith(inputs.tag, 'ios-v')"
cat >> .github/workflows/release-please.yml <<'EOF'
      - id: ios-dispatch-token
        uses: actions/create-github-app-token@64ab729a6294000f5aa4a4bc0b73d1f32bc45510
      - name: Start publish-ios.yml on the release tag
        run: echo ios
EOF
edit .github/workflows/release-please.yml '# React Native token' '# The React Native token, reworded'
commit
expect_pass 'an iOS PR may add its pair, widen the refuse step, and reword comments' 'leaves the React Native and Flutter release setup unchanged'

setup; echo 'swift2' >> sdks/ios/a.swift; echo 'ios-notes' > sdks/react-native/coproduct/b.ts; commit
expect_pass 'an iOS PR may change React Native source, which is not release setup' 'leaves the React Native and Flutter release setup unchanged'

# What it refuses on an iOS PR
setup; echo 'swift2' >> sdks/ios/a.swift; jq_edit .github/release-please-config.json '.draft = false'; commit
expect_fail 'a top-level release config change fails' 'the top-level settings of .github/release-please-config.json changed'

setup; echo 'swift2' >> sdks/ios/a.swift; jq_edit .github/release-please-config.json '.packages["sdks/flutter/coproduct"].component = "dart"'; commit
expect_fail 'a Flutter release config change fails' 'the sdks/flutter/coproduct entry of .github/release-please-config.json changed'

setup; echo 'swift2' >> sdks/ios/a.swift; jq_edit .github/.release-please-manifest.json '.["sdks/react-native/coproduct"] = "1.3.1"'; commit
expect_fail 'a React Native manifest change fails' 'the sdks/react-native/coproduct entry of .github/.release-please-manifest.json changed'

setup; echo 'swift2' >> sdks/ios/a.swift; edit .github/workflows/release-please.yml 'publish.yml/dispatches"' 'publish.yml/dispatches" -f ref=main'; commit
expect_fail 'a change to the React Native dispatch step fails' 'step with name Start publish.yml on the release tag changed'

setup; echo 'swift2' >> sdks/ios/a.swift; edit .github/workflows/release-please.yml "react-native/coproduct--release_created'] == 'true'" "react-native/coproduct--release_created'] != 'false'"; commit
expect_fail 'a change to the React Native token step fails' 'step with id dispatch-token changed'

setup; echo 'swift2' >> sdks/ios/a.swift; edit .github/workflows/release-please.yml 'publish-flutter.yml/dispatches"' 'publish-flutter.yml/dispatches" -f ref=main'; commit
expect_fail 'a change to the Flutter dispatch step fails' 'step with name Start publish-flutter.yml on the release tag changed'

setup; echo 'swift2' >> sdks/ios/a.swift; edit .github/workflows/release-please.yml "sdks/flutter/coproduct--release_created'] == 'true'" "sdks/flutter/coproduct--release_created'] == 'yes'"; commit
expect_fail 'a change to the Flutter token step fails' 'step with id flutter-dispatch-token changed'

setup; echo 'swift2' >> sdks/ios/a.swift; edit .github/workflows/release-please.yml '- name: Start publish-flutter.yml on the release tag' '- name: Start the Flutter publish'; commit
expect_fail 'renaming a guarded step fails' 'step with name Start publish-flutter.yml on the release tag changed'

setup; echo 'swift2' >> sdks/ios/a.swift; git rm -q .github/workflows/publish-flutter.yml; commit
expect_fail 'deleting publish-flutter.yml fails' '.github/workflows/publish-flutter.yml changed'

# A step the check cannot find on the base means the check itself is stale
setup; edit .github/workflows/release-please.yml 'id: flutter-dispatch-token' 'id: flutter-token'; commit
base=$(git rev-parse HEAD); echo 'swift2' >> sdks/ios/a.swift; commit
expect_fail 'a guarded step missing from the base fails' 'has no step with id flutter-dispatch-token'

# The real release-please.yml has every step the check looks for
setup real; echo 'swift2' >> sdks/ios/a.swift; commit
expect_pass 'the real release-please.yml has every guarded step' 'leaves the React Native and Flutter release setup unchanged'

# Usage
setup
if HEAD_REF=feat/x "$script" > "$scratch/out.txt" 2>&1; then fail 'a missing base fails'; else pass 'a missing base fails'; fi
if (unset HEAD_REF; "$script" "$base") > "$scratch/out.txt" 2>&1; then fail 'a missing HEAD_REF fails'; else pass 'a missing HEAD_REF fails'; fi

[ "$fails" -eq 0 ] && echo "all passed" || { echo "$fails failed"; exit 1; }
