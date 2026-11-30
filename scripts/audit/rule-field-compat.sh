#!/usr/bin/env bash
# Checks that a released SDK tag parses a targeting rule that carries bucket_by
# and an unknown field. Usage: scripts/audit/rule-field-compat.sh <tag>...
set -euo pipefail

root="$(git rev-parse --show-toplevel)"
probe="$root/scripts/audit/rule_field_probe.rs.txt"
status=0
worktree=""

# Remove the temporary worktree on any exit, including an interrupt or a
# failed command, so an aborted run leaves no registered worktree behind
cleanup() {
  if [[ -n "$worktree" ]]; then
    git worktree remove --force "$worktree" 2>/dev/null || true
    rm -rf "$worktree"
    worktree=""
  fi
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

for tag in "$@"; do
  if git grep -q "deny_unknown_fields" "$tag" -- core ffi; then
    echo "FAIL $tag rejects unknown fields"
    status=1
    continue
  fi
  worktree="$(mktemp -d)"
  git worktree add --detach --quiet "$worktree" "$tag"
  cp "$probe" "$worktree/core/coproduct-core/tests/rule_field_probe.rs"
  if (cd "$worktree" && cargo test --quiet -p coproduct-core --test rule_field_probe); then
    echo "PASS $tag ignores unknown rule fields"
  else
    echo "FAIL $tag did not parse the probe rule"
    status=1
  fi
  cleanup
done

exit "$status"
