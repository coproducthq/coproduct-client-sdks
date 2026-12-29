#!/usr/bin/env bash
# The "Decide what to post" step of the release alerts workflow, run against
# captured runs and variants of them. A wrong rule here either drops a failure
# alert or posts one nobody should get
set -uo pipefail
cd "$(git rev-parse --show-toplevel)"
wf=.github/workflows/release-alerts.yml
fixtures=scripts/release/release-alerts-fixtures
docs_line='Only the docs failed, usually because the docs site deploy failed. Re-run the docs job once that deploy passes.'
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

# check <case> <action> <title> [has:|lacks:|body-has:|body-lacks:|slack-has:|slack-lacks:<text>]...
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
        body-has:*) grep -qF -- "$text" "$body" || bad "$name: body lacks '$text'" ;;
        body-lacks:*) if grep -qF -- "$text" "$body"; then bad "$name: body contains '$text'"; fi ;;
        slack-has:*) grep -qF -- "$text" "$slack" || bad "$name: Slack text lacks '$text'" ;;
        slack-lacks:*) if grep -qF -- "$text" "$slack"; then bad "$name: Slack text contains '$text'"; fi ;;
        *) bad "$name: unknown expectation '$want'" ;;
      esac
    done
  fi
  [ -z "$case_ok" ] || echo "ok   $name${PREFIX:+ with a title prefix}: $action"
}

repo=https://github.com/coproducthq/coproduct-client-sdks
runs=$repo/actions/runs
rn_runbook="$repo/blob/main/DEVELOPMENT.md#when-a-react-native-release-goes-wrong"
flutter_runbook="$repo/blob/main/DEVELOPMENT.md#when-a-flutter-release-goes-wrong"
ios_runbook="$repo/blob/main/DEVELOPMENT.md#when-a-job-fails"
rp_runbook="$repo/blob/main/RELEASING.md#merge-one-release-pr-at-a-time"

# Each runbook link must land on a heading that exists once, so its anchor is
# the plain slug. The link text a reader clicks is only as good as its target
for pair in "DEVELOPMENT.md|When a React Native release goes wrong|$rn_runbook" \
    "DEVELOPMENT.md|When a Flutter release goes wrong|$flutter_runbook" \
    "DEVELOPMENT.md|When a job fails|$ios_runbook" \
    "RELEASING.md|Merge one release PR at a time|$rp_runbook"; do
  IFS='|' read -r doc heading url <<< "$pair"
  [ "$(grep -cxE "#+ $heading" "$doc")" = 1 ] || bad "$doc: no single heading '$heading'"
  grep -qF -- "${url#"$repo"}" "$tmp/decide.sh" || bad "decide step: no runbook link ${url#"$repo"}"
done
# The alert says whether a release reached its registry from the publish
# job's result, so a renamed job would make every alert say "not published"
for pair in 'publish.yml|Publish to npm' 'publish-flutter.yml|Publish to pub.dev' 'publish-ios.yml|Publish to the mirror'; do
  IFS='|' read -r file job <<< "$pair"
  ruby -ryaml -e 'exit YAML.load_file(ARGV[0])["jobs"].values.any? { |j| j["name"] == ARGV[1] }' \
    ".github/workflows/$file" "$job" || bad "$file: no job named '$job'"
  grep -qF -- "publish_job='$job'" "$tmp/decide.sh" || bad "decide step: no publish_job '$job'"
done

check rn-1.3.0-a1 alert 'React Native 1.3.0 release failed' \
  'has:❌' 'slack-has:*React Native 1.3.0 release failed* (attempt 1)' 'has:Not published to npm.' \
  'has:Native x86_64-apple-ios' "slack-has:<$rn_runbook|Runbook>" "slack-has:<$runs/45204698592|View run>" \
  'slack-has:ISSUE_LINK' "lacks:$docs_line" 'lacks:Result'
check rn-1.4.0-a1 alert 'React Native 1.4.0 release failed' \
  'body-has:**Failed job:** `Android build react-native`' 'slack-has:Failed job: `Android build react-native`' \
  'has:(attempt 1)' "has:$runs/47462003269" "body-has:[Runbook]($rn_runbook)" \
  "body-has:[View run]($runs/47462003269)" 'body-lacks:ISSUE_LINK' \
  'lacks:Result' 'lacks:react-native-floor' 'lacks:Publish to npm' "lacks:$docs_line"
check rn-1.4.0-a2 resolve 'React Native 1.4.0 release failed' \
  'has:✅' 'slack-has:*React Native 1.4.0 released* (attempt 2)' 'has:Live on npm.' \
  'slack-has:Live on npm. ISSUE_LINK is closed.' "slack-has:<$runs/47462003269|View run>" \
  'lacks:Runbook' 'lacks:failed' 'lacks:Failed'
check rn-1.5.0-a1 alert 'React Native 1.5.0 release failed' \
  'has:⚠️' 'has:React Native 1.5.0 published, docs failed' 'has:The package is live on npm.' "has:$docs_line"
check ios-1.2.0-a1 alert 'iOS 1.2.0 release failed' \
  'has:iOS 1.2.0 published, docs failed' 'has:live on the Swift Package Manager mirror' \
  "has:$docs_line" "slack-has:<$ios_runbook|Runbook>"
check ios-1.2.0-a2 resolve 'iOS 1.2.0 release failed' 'has:Live on the Swift Package Manager mirror.'
check flutter-1.5.0-a1 alert 'Flutter 1.5.0 release failed' \
  'has:Not published to pub.dev.' 'has:`Build, seal, and check the package`' "slack-has:<$flutter_runbook|Runbook>"
check release-please-failed alert 'Release Please failed on main' \
  'slack-has:❌ *Release Please failed on main*' 'has:A release PR, tag, or publish run may be missing.' \
  "slack-has:<$rp_runbook|Runbook>" 'has:`Release PRs and publish dispatch`'

mode='.jobs |= map(if .name == "Decide the run mode" then'
step='.steps |= map(if .name == "Say this run only checks" then'
variant checks-only-tag rn-1.4.0-a2 . "$mode $step .conclusion = \"success\" else . end) else . end)"
check checks-only-tag alert 'React Native 1.4.0 release failed' \
  'has:React Native 1.4.0 release ran checks only' 'has:Nothing was published.' 'lacks:Failed job'
variant mode-job-missing rn-1.3.0-a1 '.conclusion = "cancelled"' '.jobs = []'
check mode-job-missing alert 'React Native 1.3.0 release failed' \
  'has:Not published to npm.' 'lacks:Failed job' 'lacks:none reported'
variant mode-step-renamed rn-1.4.0-a1 . "$mode $step .name = \"Renamed\" else . end) else . end)"
check mode-step-renamed alert 'React Native 1.4.0 release failed' \
  'has:⚠️' 'has:React Native 1.4.0 release needs a check' "has:The run mode couldn't be read."
# A successful run that would resolve if the mode job or step went unchecked
variant mode-job-failed rn-1.4.0-a2 . "$mode .conclusion = \"failure\" else . end)"
check mode-job-failed alert 'React Native 1.4.0 release failed' 'has:Decide the run mode'
variant mode-step-failed rn-1.4.0-a2 . "$mode $step .conclusion = \"failure\" else . end) else . end)"
check mode-step-failed alert 'React Native 1.4.0 release failed' 'has:needs a check'
variant docs-and-other rn-1.5.0-a1 . '.jobs |= map(if .name == "Publish to npm" then .conclusion = "failure" else . end)'
check docs-and-other alert 'React Native 1.5.0 release failed' \
  'has:React Native 1.5.0 release stopped at the publish step' 'has:Check whether it reached npm.' \
  'has:Failed jobs:' 'has:`Publish to npm`' 'has:`Release the docs`' "lacks:$docs_line" 'lacks:is live'
variant unfinished-job rn-1.5.0-a1 . '.jobs |= map(if .name == "Publish to npm" then .conclusion = null elif .name == "Release the docs" then .conclusion = "neutral" else . end)'
check unfinished-job alert 'React Native 1.5.0 release failed' \
  'has:stopped at the publish step' 'has:Publish to npm' 'lacks:Release the docs'
variant published-then-failed rn-1.5.0-a1 . '.jobs |= map(if .name == "Release the docs" then .conclusion = "success" elif .name == "Publish the GitHub release" then .conclusion = "failure" else . end)'
check published-then-failed alert 'React Native 1.5.0 release failed' \
  "has:React Native 1.5.0 published, but the release didn't finish" 'has:The package is live on npm.' \
  'has:`Publish the GitHub release`' "lacks:$docs_line" 'lacks:Not published'

# A later attempt from "Re-run all jobs" can skip the publish an earlier attempt finished
variant later-attempt-skips-publish rn-1.4.0-a1 '.run_attempt = 2'
check later-attempt-skips-publish alert 'React Native 1.4.0 release failed' \
  "has:This attempt didn't reach the publish job. Check whether an earlier attempt published to npm." \
  'lacks:Not published'

# The issue step swaps ISSUE_LINK for the issue link. Its line runs here on
# text with & and \ in the URL, which a bash replacement could mangle
swap=$(ruby -ryaml -e '
  step = YAML.load_file(ARGV[0])["jobs"]["alert"]["steps"].find { |s| s["id"] == "issue" }
  print step.fetch("run").lines.grep(/ISSUE_LINK/).join
' "$wf")
if [ -z "$swap" ]; then
  bad "issue step: no ISSUE_LINK swap"
else
  got=$(text='View run · ISSUE_LINK' url='https://x/a&b\c' number=7; eval "$swap"; printf '%s' "$text")
  [ "$got" = 'View run · <https://x/a&b\c|Issue #7>' ] || bad "issue step: the swap gave '$got'"
fi

# Both Slack payloads turn link previews off, or each GitHub link could add a card
[ "$(grep -c "unfurl_links: false, unfurl_media: false" "$wf")" = 2 ] \
  || bad "$wf: a Slack payload leaves link previews on"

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
check slack-escaping alert 'React Native 1.4.0 release failed' \
  'slack-has:&lt;!channel&gt; &amp; x' 'slack-lacks:<!channel>' "slack-has:<$runs/47462003269|View run>"

PREFIX='[test] ' check rn-1.4.0-a1 alert '[test] React Native 1.4.0 release failed' 'slack-has:*[test] React Native 1.4.0 release failed*'
PREFIX='[test] ' check rn-1.4.0-a2 resolve '[test] React Native 1.4.0 release failed' 'slack-has:*[test] React Native 1.4.0 released*'
PREFIX='[test] ' check release-please-failed alert '[test] Release Please failed on main' 'slack-has:*[test] Release Please failed on main*'

[ "$fails" -eq 0 ] || { echo "$fails failure(s)"; exit 1; }
