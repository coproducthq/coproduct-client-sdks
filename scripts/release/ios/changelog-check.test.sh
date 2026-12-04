#!/usr/bin/env bash
# Proves changelog-check.sh passes a changelog with one 1.0.0 entry and no
# Unreleased section, and fails, by name, when Unreleased is left, the 1.0.0
# heading appears twice, or it is missing
set -uo pipefail
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)"
CHECK="$REPO_ROOT/scripts/release/ios/changelog-check.sh"

fail=0
T="$(mktemp -d "${TMPDIR:-/tmp}/coproduct-ios-changelog-test.XXXXXX")"
trap 'rm -rf "$T"' EXIT

ok() { printf '  ok   %s\n' "$1"; }
bad() { printf '  FAIL %s\n' "$1"; fail=1; }

if [[ ! -f "$CHECK" ]]; then
    echo "changelog-check.test: FAIL, $CHECK is missing" >&2
    exit 1
fi

printf '## 1.0.0 - 2026-12-03\n\nThe first release.\n' > "$T/pass.md"
if out="$(bash "$CHECK" "$T/pass.md" 2>&1)"; then
    ok "passes one 1.0.0 entry with no Unreleased section"
else
    bad "refused a valid changelog: $out"
fi

printf '## Unreleased\n\nA change.\n\n## 1.0.0 - 2026-12-03\n\nThe first release.\n' > "$T/unreleased.md"
if out="$(bash "$CHECK" "$T/unreleased.md" 2>&1)"; then
    bad "passed a changelog that still has Unreleased"
elif [[ "$out" == *"Unreleased"* ]]; then
    ok "refuses a changelog that still has Unreleased, by name"
else
    bad "refused Unreleased without naming it: $out"
fi

printf '## 1.0.0 - 2026-12-03\n\nOne.\n\n## 1.0.0 - 2026-12-04\n\nTwo.\n' > "$T/two.md"
if out="$(bash "$CHECK" "$T/two.md" 2>&1)"; then
    bad "passed a changelog with two 1.0.0 headings"
elif [[ "$out" == *"has 2 "* ]]; then
    ok "refuses two 1.0.0 headings and counts them"
else
    bad "refused two headings without counting them: $out"
fi

printf 'No headings at all.\n' > "$T/none.md"
if out="$(bash "$CHECK" "$T/none.md" 2>&1)"; then
    bad "passed a changelog with no 1.0.0 heading"
elif [[ "$out" == *"has 0 "* ]]; then
    ok "refuses a changelog with no 1.0.0 heading"
else
    bad "refused a missing heading without counting it: $out"
fi

if out="$(cd "$REPO_ROOT" && bash "$CHECK" 2>&1)"; then
    ok "passes the committed sdks/ios/CHANGELOG.md"
else
    bad "refused the committed sdks/ios/CHANGELOG.md: $out"
fi

if [[ "$fail" -ne 0 ]]; then
    echo "changelog-check.test: FAIL"
    exit 1
fi
echo "changelog-check.test: PASS"
