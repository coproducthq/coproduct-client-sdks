#!/usr/bin/env bash
# The "Decide what to post" step of the release alerts workflow, run against
# captured runs and variants of them. A wrong rule here either drops a failure
# alert or posts one nobody should get
set -uo pipefail
cd "$(git rev-parse --show-toplevel)"
wf=.github/workflows/release-alerts.yml
fixtures=scripts/release/release-alerts-fixtures
docs_line='The package was published. Only the docs failed. The usual cause is the docs site deploy. Re-run this job once that deploy passes.'
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
fails=0
bad() { echo "FAIL $1"; fails=$((fails + 1)); case_ok=''; }

if [ ! -f "$wf" ]; then echo "FAIL $wf: does not exist"; exit 1; fi
if ! ruby -ryaml -e '
  step = YAML.load_file(ARGV[0])["jobs"]["alert"]["steps"].find { |s| s["name"] == "Decide what to post" }
  print step.fetch("run")
' "$wf" > "$tmp/decide.sh"; then
  echo "FAIL $wf: no \"Decide what to post\" step"; exit 1
fi
cp "$fixtures"/*.json "$tmp/"

# variant <case> <captured case> <run edit> [<jobs edit>]
variant() {
  jq "$3" "$tmp/$2.run.json" > "$tmp/$1.run.json" || { echo "FAIL $1: run edit failed"; exit 1; }
  jq "${4:-.}" "$tmp/$2.jobs.json" > "$tmp/$1.jobs.json" || { echo "FAIL $1: jobs edit failed"; exit 1; }
  # An edit that matches nothing would leave the case testing the original
  if [ "$(jq -S . "$tmp/$1.run.json" "$tmp/$1.jobs.json")" = "$(jq -S . "$tmp/$2.run.json" "$tmp/$2.jobs.json")" ]; then
    echo "FAIL $1: the edit changed nothing"; exit 1
  fi
}

# check <case> <action> <title> [has:<text>|lacks:<text>|slack-has:<text>|slack-lacks:<text>]...
# has and lacks apply to both the issue body and the Slack text
check() {
  local name=$1 action=$2 title=$3
  shift 3
  local out="$tmp/out/$name${PREFIX:+-prefixed}" got want text body slack
  case_ok=1
  mkdir -p "$out"
  : > "$out/output"
  if ! RUN_FILE="$tmp/$name.run.json" JOBS_FILE="$tmp/$name.jobs.json" TITLE_PREFIX="${PREFIX:-}" \
      GITHUB_OUTPUT="$out/output" RUNNER_TEMP="$out" \
      bash --noprofile --norc -eo pipefail "$tmp/decide.sh" > "$out/log" 2>&1; then
    bad "$name: the step failed: $(cat "$out/log")"; return
  fi
  got=$(sed -n 's/^action=//p' "$out/output")
  [ "$got" = "$action" ] || bad "$name: action is '$got', expected '$action'"
  if [ "$action" = none ]; then
    if ls "$out"/*-body.md "$out"/*-slack.txt > /dev/null 2>&1; then bad "$name: wrote a message for no action"; fi
  else
    got=$(sed -n 's/^title=//p' "$out/output")
    [ "$got" = "$title" ] || bad "$name: title is '$got', expected '$title'"
    body="$out/$action-body.md" slack="$out/$action-slack.txt"
    if [ ! -s "$body" ] || [ ! -s "$slack" ]; then bad "$name: no body or Slack text"; return; fi
    if grep -qF coproduct-platform "$body" "$slack"; then bad "$name: names a private repo"; fi
    for want in "$@"; do
      text=${want#*:}
      case $want in
        has:*)
          grep -qF -- "$text" "$body" || bad "$name: body lacks '$text'"
          grep -qF -- "$text" "$slack" || bad "$name: Slack text lacks '$text'"
          ;;
        lacks:*)
          if grep -qF -- "$text" "$body"; then bad "$name: body contains '$text'"; fi
          if grep -qF -- "$text" "$slack"; then bad "$name: Slack text contains '$text'"; fi
          ;;
        slack-has:*) grep -qF -- "$text" "$slack" || bad "$name: Slack text lacks '$text'" ;;
        slack-lacks:*) if grep -qF -- "$text" "$slack"; then bad "$name: Slack text contains '$text'"; fi ;;
        *) bad "$name: unknown expectation '$want'" ;;
      esac
    done
  fi
  [ -z "$case_ok" ] || echo "ok   $name${PREFIX:+ with a title prefix}: $action"
}

runs=https://github.com/coproducthq/coproduct-client-sdks/actions/runs
rn_runbook='"When a React Native release goes wrong" in DEVELOPMENT.md'
flutter_runbook='"When a Flutter release goes wrong" in DEVELOPMENT.md'
ios_runbook="the iOS section's \"When a job fails\" in DEVELOPMENT.md"
rp_runbook='"Merge one release PR at a time" in RELEASING.md'

check rn-1.3.0-a1 alert 'react-native 1.3.0 release failed' \
  'has:Native x86_64-apple-ios' "has:$rn_runbook" "has:$runs/45204698592" "lacks:$docs_line" 'lacks:Result'
check rn-1.4.0-a1 alert 'react-native 1.4.0 release failed' \
  'has:`Android build react-native`' 'has:(attempt 1):' "has:$runs/47462003269" \
  'lacks:Result' 'lacks:react-native-floor' 'lacks:Publish to npm' "lacks:$docs_line"
check rn-1.4.0-a2 resolve 'react-native 1.4.0 release failed' "has:$runs/47462003269" 'has:(attempt 2):'
check rn-1.5.0-a1 alert 'react-native 1.5.0 release failed' "has:$docs_line"
check ios-1.2.0-a1 alert 'ios 1.2.0 release failed' "has:$docs_line" "has:$ios_runbook"
check ios-1.2.0-a2 resolve 'ios 1.2.0 release failed'
check flutter-1.5.0-a1 alert 'flutter 1.5.0 release failed' \
  'has:Build, seal, and check the package' "has:$flutter_runbook"
check release-please-failed alert 'Release Please failed on main' \
  "has:$rp_runbook" 'has:Release PRs and publish dispatch'

mode='.jobs |= map(if .name == "Decide the run mode" then'
step='.steps |= map(if .name == "Say this run only checks" then'
variant checks-only-tag rn-1.4.0-a2 . "$mode $step .conclusion = \"success\" else . end) else . end)"
check checks-only-tag alert 'react-native 1.4.0 release failed' 'has:checks-only' 'has:nothing was published'
variant mode-job-missing rn-1.3.0-a1 '.conclusion = "cancelled"' '.jobs = []'
check mode-job-missing alert 'react-native 1.3.0 release failed'
variant mode-step-renamed rn-1.4.0-a1 . "$mode $step .name = \"Renamed\" else . end) else . end)"
check mode-step-renamed alert 'react-native 1.4.0 release failed'
# A successful run that would resolve if the mode job or step went unchecked
variant mode-job-failed rn-1.4.0-a2 . "$mode .conclusion = \"failure\" else . end)"
check mode-job-failed alert 'react-native 1.4.0 release failed' 'has:Decide the run mode'
variant mode-step-failed rn-1.4.0-a2 . "$mode $step .conclusion = \"failure\" else . end) else . end)"
check mode-step-failed alert 'react-native 1.4.0 release failed'
variant docs-and-other rn-1.5.0-a1 . '.jobs |= map(if .name == "Publish to npm" then .conclusion = "failure" else . end)'
check docs-and-other alert 'react-native 1.5.0 release failed' \
  'has:Publish to npm' 'has:Release the docs' "lacks:$docs_line"
variant unfinished-job rn-1.5.0-a1 . '.jobs |= map(if .name == "Publish to npm" then .conclusion = null elif .name == "Release the docs" then .conclusion = "neutral" else . end)'
check unfinished-job alert 'react-native 1.5.0 release failed' 'has:Publish to npm' 'lacks:Release the docs'

variant not-app rn-1.4.0-a1 '.actor.id = 1'
check not-app none ''
variant not-tag rn-1.4.0-a1 '.head_branch = "main"'
check not-tag none ''
variant not-release-tag rn-1.4.0-a1 '.head_branch = "react-native-v1.4.0-rc.1"'
check not-release-tag none ''

variant release-please-dispatch release-please-failed '.event = "workflow_dispatch"'
check release-please-dispatch alert 'Release Please failed on main'
for c in success skipped neutral; do
  variant "release-please-$c" release-please-failed ".conclusion = \"$c\""
  check "release-please-$c" none ''
done
variant release-please-replaced release-please-failed '.conclusion = "cancelled"' '.jobs = []'
check release-please-replaced none ''
variant release-please-cancelled release-please-failed '.conclusion = "cancelled"' '.jobs |= map(.conclusion = "cancelled")'
check release-please-cancelled alert 'Release Please failed on main' 'has:Release Please'
variant release-please-pull-request release-please-failed '.event = "pull_request"'
check release-please-pull-request none ''
variant release-please-not-main release-please-failed '.head_branch = "fix/x"'
check release-please-not-main none ''
variant unwatched-path rn-1.4.0-a1 '.path = ".github/workflows/pr-checks.yml"'
check unwatched-path none ''

variant slack-escaping rn-1.4.0-a1 . '.jobs |= map(if .name == "Android build react-native" then .name = "<!channel> & x" else . end)'
check slack-escaping alert 'react-native 1.4.0 release failed' \
  'slack-has:&lt;!channel&gt; &amp; x' 'slack-lacks:<!channel>'

PREFIX='[test] ' check rn-1.4.0-a1 alert '[test] react-native 1.4.0 release failed' 'slack-has:[test]'
PREFIX='[test] ' check rn-1.4.0-a2 resolve '[test] react-native 1.4.0 release failed' 'slack-has:[test]'
PREFIX='[test] ' check release-please-failed alert '[test] Release Please failed on main' 'slack-has:[test]'

[ "$fails" -eq 0 ] || { echo "$fails failure(s)"; exit 1; }
