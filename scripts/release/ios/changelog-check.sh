#!/usr/bin/env bash
# Checks the hand-written iOS 1.0.0 changelog entry before the first release
# PR. release-please skips the iOS changelog, so the 1.0.0 entry must already
# be in place: exactly one 1.0.0 heading and no Unreleased section left over
#   scripts/release/ios/changelog-check.sh [changelog]
set -euo pipefail
file=${1:-sdks/ios/CHANGELOG.md}
if [[ ! -f "$file" ]]; then
    echo "iOS changelog: $file does not exist" >&2
    exit 1
fi
problems=()
if grep -qE '^##[[:space:]]+Unreleased' "$file"; then
    problems+=("$file still has an Unreleased section. Fold it into the 1.0.0 entry")
fi
count=$(grep -cE '^##[[:space:]]+1\.0\.0([^0-9.]|$)' "$file" || true)
if [[ "$count" -ne 1 ]]; then
    problems+=("$file has $count 1.0.0 headings but must have exactly one")
fi
if [[ "${#problems[@]}" -gt 0 ]]; then
    echo "iOS changelog failed:" >&2
    for p in "${problems[@]}"; do echo "  - $p" >&2; done
    exit 1
fi
echo "iOS changelog: $file has one 1.0.0 entry and no Unreleased section"
