#!/usr/bin/env bash
# Every job in the release workflows has a time limit, so a hung simulator or
# emulator fails in minutes, not after GitHub's six-hour default
set -uo pipefail
cd "$(git rev-parse --show-toplevel)"
fails=0
for wf in .github/workflows/publish.yml .github/workflows/publish-flutter.yml .github/workflows/publish-ios.yml .github/workflows/release-please.yml .github/workflows/core-trigger.yml .github/workflows/release-alerts.yml; do
  if ! missing=$(ruby -ryaml -e '
    wf = YAML.load_file(ARGV[0])
    puts wf["jobs"].reject { |_, j| j.key?("timeout-minutes") }.keys
  ' "$wf" 2>&1); then
    echo "FAIL $wf: could not parse: $missing"; fails=$((fails + 1)); continue
  fi
  if [ -z "$missing" ]; then echo "ok   $wf: every job has timeout-minutes"; else echo "FAIL $wf: no timeout-minutes on: $missing"; fails=$((fails + 1)); fi
done
# Every job that checks out code uses the one commit the resolve
# job recorded, so a run never mixes two commits
for wf in .github/workflows/publish.yml .github/workflows/publish-flutter.yml .github/workflows/publish-ios.yml; do
if ! unpinned=$(ruby -ryaml -e '
  wf = YAML.load_file(ARGV[0])
  wf["jobs"].each do |name, job|
    next if name == "resolve"
    (job["steps"] || []).each do |step|
      next unless step["uses"].to_s.start_with?("actions/checkout@")
      pinned = step.dig("with", "ref") == "${{ needs.resolve.outputs.sha }}"
      # Without resolve in needs, the output reads as empty and checkout falls
      # back to the default ref without saying so
      puts name unless pinned && Array(job["needs"]).include?("resolve")
    end
  end
' "$wf" 2>&1); then
  echo "FAIL $wf: could not parse: $unpinned"; fails=$((fails + 1))
elif [ -z "$unpinned" ]; then
  echo "ok   $wf: every build checkout uses the resolved commit"
else
  echo "FAIL $wf: checkouts not pinned to the resolved commit in: $unpinned"; fails=$((fails + 1))
fi
done
wf=.github/workflows/publish.yml

# Release mode: only the publish job holds the npm environment and the OIDC
# token, it always publishes with provenance, the jobs that write to GitHub
# wait on the release environment, and every release job runs only when the
# mode job says so. The summary job must never wait on an environment's protection rules
if ! release=$(ruby -ryaml -e '
  wf = YAML.load_file(ARGV[0])
  jobs = wf["jobs"]
  env = ->(job) { e = job["environment"]; e.is_a?(Hash) ? e["name"] : e }
  problems = []
  %w[publish confirm finish-release release-docs mark-not-published summary].each do |name|
    problems << "#{name} is missing" unless jobs.key?(name)
  end
  if (pub = jobs["publish"])
    problems << "publish has no environment: npm" unless env.(pub) == "npm"
    problems << "publish has no id-token: write" unless (pub["permissions"] || {})["id-token"] == "write"
    lines = (pub["steps"] || []).flat_map { |s| s["run"].to_s.lines }.select { |l| l =~ /\bnpm publish\b/ }
    problems << "publish runs no npm publish" if lines.empty?
    lines.each { |l| problems << "publish runs npm publish without --provenance" unless l.include?("--provenance") }
  end
  %w[finish-release release-docs mark-not-published].each do |name|
    next unless jobs[name]
    problems << "#{name} has no environment: release" unless env.(jobs[name]) == "release"
  end
  %w[publish confirm finish-release release-docs].each do |name|
    next unless jobs[name]
    problems << "#{name} has no if naming needs.mode.outputs.mode" unless jobs[name]["if"].to_s.include?("needs.mode.outputs.mode")
  end
  problems << "summary declares an environment" if jobs["summary"]&.key?("environment")
  jobs.each do |name, job|
    next if name == "publish"
    problems << "#{name} has environment: npm" if env.(job) == "npm"
    problems << "#{name} has id-token: write" if job["permissions"].is_a?(Hash) && job["permissions"]["id-token"] == "write"
    problems << "#{name} runs npm publish" if (job["steps"] || []).any? { |s| s["run"].to_s =~ /\bnpm publish\b/ }
  end
  # The summary decides the result of the run, so a job left out of its needs
  # could fail without failing the run
  if (summary = jobs["summary"])
    covered = Array(summary["needs"])
    (jobs.keys - %w[summary mark-not-published] - covered).each do |name|
      problems << "summary does not need #{name}"
    end
  end
  # The default run shell has no pipefail, so a node script piped into tee
  # would fail without failing its step
  jobs.each do |name, job|
    (job["steps"] || []).each do |s|
      run = s["run"].to_s
      next unless run =~ /\|\s*tee\b/ && run =~ /\bnode\b/
      problems << "#{name} pipes node into tee without shell: bash" unless s["shell"] == "bash"
    end
  end
  puts problems
' "$wf" 2>&1); then
  echo "FAIL $wf: could not parse: $release"; fails=$((fails + 1))
elif [ -z "$release" ]; then
  echo "ok   $wf: release jobs hold the right environments, permissions, and mode gates"
else
  while IFS= read -r line; do echo "FAIL $wf: $line"; done <<< "$release"
  fails=$((fails + 1))
fi

# Only the release automation's tag runs share a group, so a person's checks
# run on a release tag can never displace a pending release run
if ! group=$(ruby -ryaml -e '
  puts YAML.load_file(ARGV[0]).dig("concurrency", "group").to_s
' "$wf" 2>&1); then
  echo "FAIL $wf: could not parse: $group"; fails=$((fails + 1))
elif [ "$group" = "\${{ github.ref_type == 'tag' && github.actor_id == '345134390' && format('publish-react-native-{0}', github.ref_name) || format('publish-checks-{0}', github.run_id) }}" ]; then
  echo "ok   $wf: only the release automation's tag runs share a concurrency group"
else
  echo "FAIL $wf: the concurrency group does not key release runs by the release App and the rest by run: $group"; fails=$((fails + 1))
fi

# The run title marks every run that cannot release, from the same test of the
# release App as the concurrency group, so a release is never titled checks only
if ! title=$(ruby -ryaml -e '
  puts YAML.load_file(ARGV[0])["run-name"].to_s
' "$wf" 2>&1); then
  echo "FAIL $wf: could not parse: $title"; fails=$((fails + 1))
elif [ "$title" = "\${{ github.ref_type == 'tag' && github.actor_id == '345134390' && format('Publish {0}', github.ref_name) || format('Publish {0} (checks only)', inputs.ref || github.ref_name) }}" ]; then
  echo "ok   $wf: the run title marks every run the release automation did not start on a tag"
else
  echo "FAIL $wf: the run title does not mark checks-only runs by the release App: $title"; fails=$((fails + 1))
fi

# The mode seam: only the mode job's decision lets publish run, and that
# decision reads the run's own identity, never a value a caller can set
if ! seam=$(ruby -ryaml -e '
  wf = YAML.load_file(ARGV[0])
  jobs = wf["jobs"]
  problems = []
  pub = jobs["publish"] || {}
  cond = pub["if"].to_s.strip
  # A status function such as always() would let publish run past a failed or
  # skipped mode job, so the condition is pinned exactly
  problems << "publish if is not exactly needs.mode.outputs.mode == release: #{cond}" unless cond == "needs.mode.outputs.mode == '\''release'\''"
  problems << "publish if calls a status function: #{cond}" if cond =~ /\b(always|failure|success|cancelled)\s*\(/
  mode = (jobs.dig("mode", "steps") || []).find { |s| s["id"] == "mode" }
  expected = {
    "ACTOR_ID" => "${{ github.actor_id }}",
    "REF_TYPE" => "${{ github.ref_type }}",
    "REF_NAME" => "${{ github.ref_name }}",
    "RESOLVED_SHA" => "${{ needs.resolve.outputs.sha }}",
    "RUN_SHA" => "${{ github.sha }}",
  }
  if mode.nil?
    problems << "the mode job has no step with id: mode"
  else
    problems << "the mode step does not run release-mode.mjs" unless mode["run"].to_s.include?("scripts/release/react-native/release-mode.mjs")
    got = mode["env"] || {}
    problems << "the mode step env is not exactly #{expected.inspect}: #{got.inspect}" unless got == expected
  end
  # The tarball must carry the version the mode job decided, checked after
  # the package is verified and before the registry is read or written
  steps = pub["steps"] || []
  verify = steps.index { |s| s["run"].to_s.include?("sha256sum -c") }
  version = steps.index do |s|
    run = s["run"].to_s
    run.include?("pkg/react-native.tgz") && run.include?("package/package.json") &&
      (s["env"] || {}).values.include?("${{ needs.mode.outputs.version }}")
  end
  state = steps.index { |s| s["run"].to_s.include?("registry.mjs state") }
  publish = steps.index { |s| s["run"].to_s =~ /\bnpm publish\b/ }
  if version.nil?
    problems << "publish has no step that checks the tarball version against needs.mode.outputs.version"
  else
    problems << "the tarball version step does not use shell: bash" unless steps[version]["shell"] == "bash"
    problems << "the tarball version step does not come after the SHA-256 verification" unless verify && verify < version
    problems << "the tarball version step does not come before the registry state step" unless state && version < state
    problems << "the tarball version step does not come before npm publish" unless publish && version < publish
  end
  puts problems
' "$wf" 2>&1); then
  echo "FAIL $wf: could not parse: $seam"; fails=$((fails + 1))
elif [ -z "$seam" ]; then
  echo "ok   $wf: publish runs only on the mode decision, which reads the run identity and the tarball version"
else
  while IFS= read -r line; do echo "FAIL $wf: $line"; done <<< "$seam"
  fails=$((fails + 1))
fi

# The Flutter publish workflow holds the same release guarantees as React
# Native's, with pub.dev in place of npm and one sealed tar carried from the
# job that built and tested it to the jobs that verify and publish it
fwf=.github/workflows/publish-flutter.yml
# Read from their owners rather than copied here, so the matrix and the build
# jobs are held to the lists the scripts actually use
WANT_GATE_GROUPS="$(bash -c 'source scripts/release/flutter/lib/gates.sh && printf "%s" "$GATES_GROUPS"')"
FINALIZE_BUILD_JOBS="$(sed -n "s/^const BUILD_JOBS = \[\(.*\)\];$/\1/p" scripts/release/flutter/finalize.mjs | tr -d "' " | tr , " ")"
export WANT_GATE_GROUPS FINALIZE_BUILD_JOBS
if ! flutter=$(ruby -ryaml -e '
  wf = YAML.load_file(ARGV[0])
  q = "\x27"
  jobs = wf["jobs"] || {}
  env = ->(job) { e = job["environment"]; e.is_a?(Hash) ? e["name"] : e }
  steps_of = ->(name) { (jobs[name] || {})["steps"] || [] }
  needs_of = ->(name) { Array((jobs[name] || {})["needs"]) }
  all_steps = jobs.flat_map { |name, job| (job["steps"] || []).map { |s| [name, s] } }
  problems = []
  %w[resolve mode pipeline gates verify-package publish confirm finish-release release-docs summary mark-not-published].each do |name|
    problems << "#{name} is missing" unless jobs.key?(name)
  end
  problems << "top-level permissions is not exactly contents: read" unless wf["permissions"] == { "contents" => "read" }

  # Only runs the release automation starts on a tag share a group, so checks
  # a person runs on a release tag can never displace a pending release run
  want_group = "${{ github.ref_type == #{q}tag#{q} && github.actor_id == #{q}345134390#{q} && " \
    "format(#{q}publish-flutter-{0}#{q}, github.ref_name) || format(#{q}publish-flutter-checks-{0}#{q}, github.run_id) }}"
  group = wf.dig("concurrency", "group").to_s
  problems << "the concurrency group is not exactly #{want_group}: #{group}" unless group == want_group
  problems << "concurrency cancels in progress" unless wf.dig("concurrency", "cancel-in-progress") == false

  # The run title marks every run that cannot release, from the same test of
  # the release App as the concurrency group
  want_title = "${{ github.ref_type == #{q}tag#{q} && github.actor_id == #{q}345134390#{q} && " \
    "format(#{q}Publish Flutter {0}#{q}, github.ref_name) || format(#{q}Publish Flutter {0} (checks only)#{q}, inputs.ref || github.ref_name) }}"
  title = wf["run-name"].to_s
  problems << "the run title is not exactly #{want_title}: #{title}" unless title == want_title

  # The mode seam: only the decision of the mode job lets publish run, and
  # that decision reads the identity of the run, never a value a caller can set
  mode = steps_of.("mode").find { |s| s["id"] == "mode" }
  want_env = {
    "ACTOR_ID" => "${{ github.actor_id }}",
    "REF_TYPE" => "${{ github.ref_type }}",
    "REF_NAME" => "${{ github.ref_name }}",
    "RESOLVED_SHA" => "${{ needs.resolve.outputs.sha }}",
    "RUN_SHA" => "${{ github.sha }}",
  }
  if mode.nil?
    problems << "the mode job has no step with id: mode"
  else
    problems << "the mode step does not run the Flutter release-mode.mjs" unless mode["run"].to_s.include?("scripts/release/flutter/release-mode.mjs")
    problems << "the mode step env is not exactly #{want_env.inspect}: #{(mode["env"] || {}).inspect}" unless mode["env"] == want_env
  end

  # Only publish holds the pub.dev environment and the OIDC token, and it runs
  # only when the mode job says so, with no status function to run it past a
  # failed or skipped job
  pub = jobs["publish"] || {}
  problems << "publish has no environment: pub.dev" unless env.(pub) == "pub.dev"
  problems << "publish permissions are not exactly contents: read and id-token: write" unless pub["permissions"] == { "contents" => "read", "id-token" => "write" }
  cond = pub["if"].to_s.strip
  problems << "publish if is not exactly needs.mode.outputs.mode == release: #{cond}" unless cond == "needs.mode.outputs.mode == #{q}release#{q}"
  problems << "publish does not need verify-package" unless needs_of.("publish").include?("verify-package")
  problems << "publish does not need gates" unless needs_of.("publish").include?("gates")
  problems << "publish does not need mode" unless needs_of.("publish").include?("mode")
  jobs.each do |name, job|
    next if name == "publish"
    problems << "#{name} has environment: pub.dev" if env.(job) == "pub.dev"
    problems << "#{name} has id-token: write" if job["permissions"].is_a?(Hash) && job["permissions"]["id-token"] == "write"
  end
  %w[finish-release release-docs mark-not-published].each do |name|
    problems << "#{name} has no environment: release" unless jobs[name] && env.(jobs[name]) == "release"
  end
  %w[publish confirm finish-release release-docs].each do |name|
    problems << "#{name} has no if naming needs.mode.outputs.mode" unless jobs[name] && jobs[name]["if"].to_s.include?("needs.mode.outputs.mode")
  end
  problems << "summary declares an environment" if jobs["summary"]&.key?("environment")
  # verify-package proves the handoff on every run, so a rehearsal exercises it
  problems << "verify-package has an if, so it does not run in every mode" if jobs["verify-package"]&.key?("if")
  problems << "verify-package does not need pipeline" unless needs_of.("verify-package").include?("pipeline")
  problems << "confirm does not need publish" unless needs_of.("confirm").include?("publish")

  # The pipeline uploads the one tar it packed, unarchived and named only by
  # its file, so a download by that name gets exactly that file
  sha_out = "${{ needs.pipeline.outputs.sha256 }}"
  pack = steps_of.("pipeline").find { |s| s["run"].to_s.include?("handoff.sh pack") }
  if pack.nil?
    problems << "pipeline runs no handoff.sh pack"
  else
    out = (jobs["pipeline"]["outputs"] || {})["sha256"].to_s
    problems << "pipeline output sha256 does not come from the handoff.sh pack step" unless pack["id"] && out == "${{ steps.#{pack["id"]}.outputs.sha256 }}"
  end
  uploads = all_steps.select { |_, s| s["uses"].to_s.start_with?("actions/upload-artifact@") }
  tar_uploads = uploads.select { |_, s| s.to_s.include?("flutter-package.tar") }
  if tar_uploads.length != 1
    problems << "#{tar_uploads.length} steps upload flutter-package.tar, not exactly one"
  else
    name, s = tar_uploads.first
    w = s["with"] || {}
    problems << "the tar is uploaded from #{name}, not pipeline" unless name == "pipeline"
    problems << "the tar upload path is not exactly ${{ runner.temp }}/flutter-package.tar: #{w["path"]}" unless w["path"] == "${{ runner.temp }}/flutter-package.tar"
    problems << "the tar upload does not set archive: false" unless w["archive"] == false
    problems << "the tar upload sets name:, which archive: false ignores" if w.key?("name")
    problems << "the tar upload does not fail when the file is missing" unless w["if-no-files-found"] == "error"
  end
  downloads = all_steps.select { |_, s| s["uses"].to_s.start_with?("actions/download-artifact@") }
  problems << "no job downloads the tar" if downloads.empty?
  downloads.each do |name, s|
    w = s["with"] || {}
    problems << "a download in #{name} does not request exactly name: flutter-package.tar" unless w["name"] == "flutter-package.tar" && !w.key?("pattern")
    problems << "a download in #{name} does not go to ${{ runner.temp }}/handoff" unless w["path"] == "${{ runner.temp }}/handoff"
    # Every job that downloads the tar unpacks it through the checked handoff
    unpacks = steps_of.(name).select { |u| u["run"].to_s.include?("handoff.sh unpack") }
    problems << "#{name} downloads the tar but never runs handoff.sh unpack" if unpacks.empty?
  end
  # Each unpack checks the SHA-256 the pipeline recorded and extracts into a
  # new directory, never the one the download wrote the tar into
  want_unpack = "scripts/release/flutter/ci/handoff.sh unpack \"$RUNNER_TEMP/handoff/flutter-package.tar\" \"$PACKAGE_SHA256\" \"$RUNNER_TEMP/package\""
  all_steps.each do |name, s|
    run = s["run"].to_s
    next unless run.include?("handoff.sh unpack")
    problems << "the unpack in #{name} is not exactly #{want_unpack}" unless run.lines.map(&:strip).include?(want_unpack)
    problems << "the unpack in #{name} does not read PACKAGE_SHA256 from the pipeline output" unless (s["env"] || {})["PACKAGE_SHA256"] == sha_out
    problems << "#{name} unpacks without needing pipeline" unless needs_of.(name).include?("pipeline")
  end
  all_steps.each do |name, s|
    problems << "#{name} extracts a tar outside handoff.sh" if s["run"].to_s =~ /\btar\s+-?x/
  end

  # The pipeline builds and seals the package under the archive set, which runs
  # no gate, and its logs live under the runner temp directory, outside the
  # checkout, and are uploaded when it fails
  measure = steps_of.("pipeline").find { |s| s["run"].to_s.include?("scripts/release/flutter/measure.sh") }
  if measure.nil?
    problems << "pipeline does not run measure.sh"
  else
    e = measure["env"] || {}
    problems << "measure.sh does not run with COPRODUCT_RELEASE_GATES=archive" unless e["COPRODUCT_RELEASE_GATES"] == "archive"
    %w[COPRODUCT_RELEASE_STAGE COPRODUCT_RELEASE_OUT COPRODUCT_FLUTTER_ARCHIVE_DIR COPRODUCT_CONSUMER_DIR COPRODUCT_GATE_LOG_DIR].each do |k|
      problems << "measure.sh #{k} is not under ${{ runner.temp }}: #{e[k].inspect}" unless e[k].to_s.start_with?("${{ runner.temp }}/")
    end
    logs = steps_of.("pipeline").find do |s|
      s["uses"].to_s.start_with?("actions/upload-artifact@") && s["if"].to_s.strip == "failure()" &&
        (s["with"] || {})["path"] == e["COPRODUCT_GATE_LOG_DIR"]
    end
    problems << "pipeline does not upload COPRODUCT_GATE_LOG_DIR when it fails" if logs.nil?
  end

  # The gates run in one matrix job, one leg per group lib/gates.sh declares,
  # so a group dropped from the matrix stops a test rather than a gate. Every
  # leg runs to the end, so a re-run repeats only the legs that failed
  gates = jobs["gates"] || {}
  want_groups = ENV.fetch("WANT_GATE_GROUPS").split
  got_groups = Array(gates.dig("strategy", "matrix", "group"))
  problems << "the gates matrix is not exactly the groups #{want_groups.inspect}: #{got_groups.inspect}" unless got_groups == want_groups
  problems << "the gates matrix does not set fail-fast: false" unless gates.dig("strategy", "fail-fast") == false
  problems << "gates does not need pipeline" unless needs_of.("gates").include?("pipeline")
  # Either would let a failed leg read as success to publish
  problems << "gates has an if, which could run it past a failed pipeline or hide a failed leg from publish" if gates.key?("if")
  problems << "gates continues on error" if gates.key?("continue-on-error") || steps_of.("gates").any? { |s| s.key?("continue-on-error") }
  run_gates = steps_of.("gates").find { |s| s["run"].to_s.include?("scripts/release/flutter/ci/run-gates.sh") }
  if run_gates.nil?
    problems << "gates does not run run-gates.sh"
  else
    e = run_gates["env"] || {}
    problems << "run-gates.sh does not run with COPRODUCT_RELEASE_GATES=ci" unless e["COPRODUCT_RELEASE_GATES"] == "ci"
    problems << "run-gates.sh does not take its group from the matrix" unless e["COPRODUCT_GATES_GROUP"] == "${{ matrix.group }}"
    %w[COPRODUCT_FLUTTER_ARCHIVE_DIR COPRODUCT_CONSUMER_DIR COPRODUCT_GATE_LOG_DIR].each do |k|
      problems << "run-gates.sh #{k} is not under ${{ runner.temp }}: #{e[k].inspect}" unless e[k].to_s.start_with?("${{ runner.temp }}/")
    end
    problems << "run-gates.sh has no COPRODUCT_ACCEPTANCE_TIMEOUT_MINUTES" unless e["COPRODUCT_ACCEPTANCE_TIMEOUT_MINUTES"].to_s =~ /\A\d+\z/
    problems << "run-gates.sh does not read the unpacked stage" unless run_gates["run"].to_s.include?(%q{run-gates.sh "$RUNNER_TEMP/package/stage"})
    logs = steps_of.("gates").find do |s|
      s["uses"].to_s.start_with?("actions/upload-artifact@") && s["if"].to_s.strip == "failure()" &&
        (s["with"] || {})["path"] == e["COPRODUCT_GATE_LOG_DIR"]
    end
    problems << "gates does not upload COPRODUCT_GATE_LOG_DIR when it fails" if logs.nil?
    problems << "the gate logs of one leg would overwrite those of another" if logs && !(logs["with"] || {})["name"].to_s.include?("${{ matrix.group }}")
  end
  sim = steps_of.("gates").find { |s| s["id"] == "sim" }
  problems << "the simulator boots for a group other than no-rust: #{sim && sim["if"].inspect}" unless sim && sim["if"].to_s.strip == "matrix.group == #{q}no-rust#{q}"
  problems << "the pipeline still boots a simulator" if steps_of.("pipeline").any? { |s| s["run"].to_s.include?("simctl boot") }
  # A gate leg starts minutes after the boot rather than an hour, so the boot
  # step waits for the simulator to answer the call the iOS acceptance run makes
  problems << "the simulator boot has no timeout-minutes, so a hung probe holds the leg" unless sim && sim["timeout-minutes"].to_s =~ /\A\d+\z/
  problems << "the simulator boot does not wait for simctl uninstall to answer" unless sim && sim["run"].to_s.lines.any? { |l| l.strip.start_with?(%q{xcrun simctl uninstall "$ID" app.coproduct.consumer.flutter}) }

  # Every job publish waits for is a build job to finalize, so a failure that
  # stops the publish also marks the release not published
  build_jobs = ENV.fetch("FINALIZE_BUILD_JOBS").split
  problems << "finalize.mjs BUILD_JOBS #{build_jobs.sort.inspect} is not the jobs publish needs #{needs_of.("publish").sort.inspect}" unless build_jobs.sort == needs_of.("publish").sort

  # The OIDC token, its registration with pub, and the publish share one step,
  # so the token exists only where it is used
  pub_steps = steps_of.("publish")
  oidc = pub_steps.select { |s| s["run"].to_s.include?("ACTIONS_ID_TOKEN_REQUEST_URL") }
  if oidc.length != 1
    problems << "#{oidc.length} publish steps request an OIDC token, not exactly one"
  else
    run = oidc.first["run"].to_s
    problems << "the OIDC request does not name audience https://pub.dev" unless run.include?("audience=https://pub.dev")
    problems << "the OIDC token is not masked" unless run.include?("::add-mask::")
    problems << "the OIDC step does not export PUB_TOKEN" unless run =~ /^\s*export PUB_TOKEN\b/
    problems << "the OIDC step does not run flutter pub token add https://pub.dev --env-var PUB_TOKEN" unless run.include?("flutter pub token add https://pub.dev --env-var PUB_TOKEN")
    problems << "the OIDC step does not run scripts/release/flutter/publish.sh --force" unless run.include?("scripts/release/flutter/publish.sh --force")
    %w[already-published mismatch stale retracted].each do |st|
      problems << "the publish step does not handle #{st}" unless run =~ /^\s*#{Regexp.escape(st)}\)/
    end
    problems << "the publish step does not name the runbook" unless run.include?("bad-version runbook in DEVELOPMENT.md")
  end
  # With the OIDC permission, setup-dart mints a pub.dev token and exports it
  # to every later step, so the step right after it drops that token
  drop_run = "dart pub token remove --all\necho \"PUB_TOKEN=\" >> \"$GITHUB_ENV\"\n"
  dart_at = pub_steps.each_index.select { |i| pub_steps[i]["uses"].to_s.start_with?("dart-lang/setup-dart@") }
  drop = nil
  if dart_at.length != 1
    problems << "publish runs setup-dart #{dart_at.length} times, not once"
  else
    drop = pub_steps[dart_at.first + 1]
    problems << "the step after setup-dart in publish does not drop its pub.dev token" unless drop && drop["run"] == drop_run && drop["env"].nil?
  end
  all_steps.each do |name, s|
    next if oidc.include?(s) || s.equal?(drop)
    text = s.to_s
    problems << "a step in #{name} other than the publish step touches the OIDC token" if text.include?("ACTIONS_ID_TOKEN_REQUEST")
    problems << "a step in #{name} other than the publish step uses PUB_TOKEN" if text.include?("PUB_TOKEN")
    problems << "a step in #{name} other than the publish step runs publish.sh" if text.include?("publish.sh")
    problems << "a step in #{name} adds a pub token" if text.include?("pub token add")
    s["run"].to_s.lines.each do |l|
      problems << "a step in #{name} runs pub publish without --dry-run: #{l.strip}" if l =~ /\bpub publish\b/ && !l.include?("--dry-run")
    end
  end
  # Before the registry is read or written, the stage must carry the version
  # the mode job decided
  version = pub_steps.index do |s|
    s["run"].to_s.include?("$RUNNER_TEMP/package/stage/pubspec.yaml") &&
      (s["env"] || {}).values.include?("${{ needs.mode.outputs.version }}")
  end
  state = pub_steps.index { |s| s["run"].to_s.include?("registry.mjs state coproduct") }
  unpack = pub_steps.index { |s| s["run"].to_s.include?("handoff.sh unpack") }
  publish = pub_steps.index { |s| s["run"].to_s.include?("publish.sh --force") }
  if version.nil?
    problems << "publish has no step that checks the stage version against needs.mode.outputs.version"
  else
    problems << "the stage version step does not come after the unpack" unless unpack && unpack < version
    problems << "the stage version step does not come before the registry state step" unless state && version < state
  end
  problems << "the registry state step does not come before the publish" unless state && publish && state < publish
  if state
    problems << "the registry state step does not use shell: bash" unless pub_steps[state]["shell"] == "bash"
    problems << "the registry state step has no id: state" unless pub_steps[state]["id"] == "state"
  end
  problems << "the publish step does not read STATE from steps.state" unless publish && (pub_steps[publish]["env"] || {})["STATE"] == "${{ steps.state.outputs.state }}"

  # verify-package checks the seal and runs the pub dry run on the unpacked stage
  vp = steps_of.("verify-package").map { |s| s["run"].to_s }.join("\n")
  problems << "verify-package does not run verify-seal.sh" unless vp.include?("scripts/release/flutter/verify-seal.sh")
  problems << "verify-package does not run dry-run-check.sh on the stage" unless vp.include?("scripts/release/flutter/ci/dry-run-check.sh \"$RUNNER_TEMP/package/stage\"")
  problems << "confirm does not run registry.mjs confirm coproduct" unless steps_of.("confirm").any? { |s| s["run"].to_s.include?("registry.mjs confirm coproduct \"$VERSION\" \"$RUNNER_TEMP/package/out/seal.txt\"") }

  mv = "${{ needs.mode.outputs.version }}"
  fr = steps_of.("finish-release").find { |s| s["run"].to_s.include?("gh release edit") }
  if fr.nil?
    problems << "finish-release runs no gh release edit"
  else
    problems << "finish-release does not set --draft=false --title \"flutter: v$VERSION\"" unless fr["run"].to_s.include?("--draft=false --title \"flutter: v$VERSION\"")
    problems << "finish-release VERSION is not the mode version" unless (fr["env"] || {})["VERSION"] == mv
  end
  mnp = steps_of.("mark-not-published").find { |s| s["run"].to_s.include?("gh release edit") }
  problems << "mark-not-published does not set the not-published title" unless mnp && mnp["run"].to_s.include?("--title \"flutter: v$VERSION (not published)\"")
  problems << "mark-not-published does not run only on the summary action" unless jobs.dig("mark-not-published", "if").to_s.strip == "always() && needs.summary.outputs.action == #{q}mark-not-published#{q}"
  docs = steps_of.("release-docs").find { |s| s["run"].to_s.include?("sdk-docs-release.yml/dispatches") }
  if docs.nil?
    problems << "release-docs dispatches no sdk-docs-release.yml"
  else
    run = docs["run"].to_s
    problems << "release-docs does not pass sdk=flutter" unless run.include?("-f \x27inputs[sdk]=flutter\x27")
    problems << "release-docs does not pass the version" unless run.include?("-f \"inputs[version]=$VERSION\"")
    problems << "release-docs VERSION is not the mode version" unless (docs["env"] || {})["VERSION"] == mv
    problems << "release-docs does not watch the run" unless run.include?("gh run watch")
  end
  wait = steps_of.("release-docs").find { |s| s["run"].to_s.include?("registry.mjs latest coproduct") }
  problems << "release-docs does not wait for pub.dev to serve the version as latest" unless wait && steps_of.("release-docs").index(wait) < steps_of.("release-docs").index(docs).to_i

  # The summary decides the result of the run, so a job left out of its needs
  # could fail without failing the run
  summary = jobs["summary"] || {}
  problems << "summary does not run checks-result.sh" unless steps_of.("summary").any? { |s| s["run"].to_s.include?("scripts/release/checks-result.sh") }
  problems << "summary does not run the Flutter finalize.mjs" unless steps_of.("summary").any? { |s| s["run"].to_s.include?("scripts/release/flutter/finalize.mjs") }
  problems << "summary if is not always()" unless summary["if"].to_s.strip == "always()"
  (jobs.keys - %w[summary mark-not-published] - needs_of.("summary")).each { |name| problems << "summary does not need #{name}" }
  (needs_of.("summary") - jobs.keys).each { |name| problems << "summary needs #{name}, which does not exist" }

  # Every step that pipes runs under bash, whose pipefail lets a failure
  # anywhere in the pipe fail the step
  all_steps.each do |name, s|
    run = s["run"].to_s
    next unless run.gsub("||", "") =~ /\|/
    problems << "a step in #{name} pipes without shell: bash: #{s["name"] || s["id"] || run.lines.first.strip}" unless s["shell"] == "bash"
  end
  # Expressions reach a shell only through env, never spliced into the script
  all_steps.each do |name, s|
    problems << "a run script in #{name} contains ${{ }}: #{s["name"] || s["id"] || s["run"].to_s.lines.first}" if s["run"].to_s.include?("${{")
  end
  puts problems
' "$fwf" 2>&1); then
  echo "FAIL $fwf: could not parse: $flutter"; fails=$((fails + 1))
elif [ -z "$flutter" ]; then
  echo "ok   $fwf: publishes only on the mode decision, from the one sealed tar, through pub.dev OIDC"
else
  while IFS= read -r line; do echo "FAIL $fwf: $line"; done <<< "$flutter"
  fails=$((fails + 1))
fi

# The iOS publish workflow holds the same release guarantees as Flutter's,
# with the read-only mirror in place of pub.dev. One staged tar goes from the
# job that built and gated it to the job that publishes it, and only that job
# holds a mirror token that can write
iwf=.github/workflows/publish-ios.yml
if [ ! -f "$iwf" ]; then
  echo "FAIL $iwf: does not exist"; fails=$((fails + 1))
elif ! ios=$(ruby -ryaml -e '
  wf = YAML.load_file(ARGV[0])
  raw = File.read(ARGV[0])
  q = "\x27"
  jobs = wf["jobs"] || {}
  env = ->(job) { e = job["environment"]; e.is_a?(Hash) ? e["name"] : e }
  steps_of = ->(name) { (jobs[name] || {})["steps"] || [] }
  needs_of = ->(name) { Array((jobs[name] || {})["needs"]) }
  all_steps = jobs.flat_map { |name, job| (job["steps"] || []).map { |s| [name, s] } }
  label = ->(s) { s["name"] || s["id"] || s["uses"] || s["run"].to_s.lines.first.to_s.strip }
  problems = []
  want_jobs = %w[resolve mode mirror-preflight build publish confirm finish-release release-docs summary mark-not-published]
  problems << "the jobs are not exactly #{want_jobs.inspect}: #{jobs.keys.inspect}" unless jobs.keys.sort == want_jobs.sort
  problems << "top-level permissions is not exactly contents: read" unless wf["permissions"] == { "contents" => "read" }

  # Only runs the release automation starts on a tag share a group, so checks
  # a person runs on a release tag can never displace a pending release run
  want_group = "${{ github.ref_type == #{q}tag#{q} && github.actor_id == #{q}345134390#{q} && " \
    "format(#{q}publish-ios-{0}#{q}, github.ref_name) || format(#{q}publish-ios-checks-{0}#{q}, github.run_id) }}"
  group = wf.dig("concurrency", "group").to_s
  problems << "the concurrency group is not exactly #{want_group}: #{group}" unless group == want_group
  problems << "concurrency cancels in progress" unless wf.dig("concurrency", "cancel-in-progress") == false
  want_title = "${{ github.ref_type == #{q}tag#{q} && github.actor_id == #{q}345134390#{q} && " \
    "format(#{q}Publish iOS {0}#{q}, github.ref_name) || format(#{q}Publish iOS {0} (checks only)#{q}, inputs.ref || github.ref_name) }}"
  title = wf["run-name"].to_s
  problems << "the run title is not exactly #{want_title}: #{title}" unless title == want_title

  # The mode seam: only the decision of the mode job lets publish run, and
  # that decision reads the identity of the run, never a value a caller can set
  mode = steps_of.("mode").find { |s| s["id"] == "mode" }
  want_env = {
    "ACTOR_ID" => "${{ github.actor_id }}",
    "REF_TYPE" => "${{ github.ref_type }}",
    "REF_NAME" => "${{ github.ref_name }}",
    "RESOLVED_SHA" => "${{ needs.resolve.outputs.sha }}",
    "RUN_SHA" => "${{ github.sha }}",
  }
  if mode.nil?
    problems << "the mode job has no step with id: mode"
  else
    problems << "the mode step does not run the iOS release-mode.mjs" unless mode["run"].to_s.include?("scripts/release/ios/release-mode.mjs")
    problems << "the mode step env is not exactly #{want_env.inspect}: #{(mode["env"] || {}).inspect}" unless mode["env"] == want_env
  end

  # Every App token scoped to the mirror is read-only except the one publish
  # mints, and publish alone holds the OIDC token the attestation needs
  perms = ->(s) { (s["with"] || {}).select { |k, _| k.start_with?("permission-") } }
  mirror_tokens = all_steps.select do |_, s|
    s["uses"].to_s.start_with?("actions/create-github-app-token@") && (s["with"] || {})["repositories"].to_s.include?("coproduct-ios-sdk")
  end
  writers = mirror_tokens.select { |_, s| perms.(s)["permission-contents"] != "read" }.map(&:first)
  problems << "the jobs with a mirror token that can write are not exactly publish: #{writers.inspect}" unless writers == ["publish"]
  want_write = { "permission-contents" => "write", "permission-administration" => "read" }
  want_read = { "permission-contents" => "read", "permission-administration" => "read" }
  mirror_tokens.each do |name, s|
    w = s["with"] || {}
    want = name == "publish" ? want_write : want_read
    problems << "the mirror token in #{name} permissions are not exactly #{want.inspect}: #{perms.(s).inspect}" unless perms.(s) == want
    problems << "the mirror token in #{name} is not owner: coproducthq, repositories: coproduct-ios-sdk" unless w["owner"] == "coproducthq" && w["repositories"] == "coproduct-ios-sdk"
    problems << "the mirror token in #{name} is not minted from the release App" unless w["client-id"] == "${{ secrets.RELEASE_APP_CLIENT_ID }}" && w["private-key"] == "${{ secrets.RELEASE_APP_KEY }}"
  end
  # An App token with an owner and no repositories reaches every repository
  # the App is installed on
  all_steps.each do |name, s|
    next unless s["uses"].to_s.start_with?("actions/create-github-app-token@")
    w = s["with"] || {}
    problems << "an App token in #{name} sets owner without repositories" if w.key?("owner") && w["repositories"].to_s.strip.empty?
  end
  %w[mirror-preflight publish].each do |name|
    n = mirror_tokens.count { |j, _| j == name }
    problems << "#{name} mints #{n} mirror tokens, not exactly one" unless n == 1
  end
  jobs.each do |name, job|
    next if name == "publish"
    problems << "#{name} has id-token: write" if job["permissions"].is_a?(Hash) && job["permissions"]["id-token"] == "write"
    problems << "#{name} has attestations: write" if job["permissions"].is_a?(Hash) && job["permissions"]["attestations"] == "write"
  end

  # The preflight rehearses the mirror credentials from reviewed main in a
  # checks run, and writes nothing
  pf = jobs["mirror-preflight"] || {}
  want_pf_if = "needs.mode.outputs.mode == #{q}checks#{q} && github.ref == #{q}refs/heads/main#{q}"
  problems << "mirror-preflight if is not exactly #{want_pf_if}: #{pf["if"]}" unless pf["if"].to_s.strip == want_pf_if
  problems << "mirror-preflight does not need mode" unless needs_of.("mirror-preflight").include?("mode")
  problems << "mirror-preflight has no environment: release" unless env.(pf) == "release"
  problems << "mirror-preflight does not run on ubuntu-24.04" unless pf["runs-on"] == "ubuntu-24.04"
  problems << "mirror-preflight timeout is not 5" unless pf["timeout-minutes"] == 5
  problems << "mirror-preflight sets permissions" if pf.key?("permissions")
  pf_run = steps_of.("mirror-preflight").map { |s| s["run"].to_s }.join("\n")
  problems << "mirror-preflight does not check immutable releases" unless pf_run.include?("repos/coproducthq/coproduct-ios-sdk/immutable-releases")
  problems << "mirror-preflight does not check the rulesets" unless pf_run.include?("repos/coproducthq/coproduct-ios-sdk/rulesets")
  problems << "mirror-preflight names a write method or a push" if pf_run =~ /-X\s*(POST|PUT|PATCH|DELETE)|--method|git push/
  problems << "mirror-preflight checks out code" if steps_of.("mirror-preflight").any? { |s| s["uses"].to_s.start_with?("actions/checkout@") }

  # Publish holds the release environment, runs only when the mode job says
  # so, with no status function, and never waits on the preflight, which a
  # release run skips
  pub = jobs["publish"] || {}
  # The release environment also admits main, where a dispatch can name any
  # pushed commit as its ref, and that commit decides the mode. So every job
  # that holds the environment to write, except the read-only preflight, also
  # requires a tag the release App pushed, a condition only this reviewed file
  # can set. Each if is exact, so a status function or a dropped guard fails
  release_guard = "github.ref_type == #{q}tag#{q} && github.actor_id == #{q}345134390#{q}"
  on_release = "#{release_guard} && needs.mode.outputs.mode == #{q}release#{q}"
  want_ifs = {
    "publish" => on_release,
    "confirm" => on_release,
    "finish-release" => on_release,
    "release-docs" => on_release,
    "mark-not-published" => "always() && #{release_guard} && needs.summary.outputs.action == #{q}mark-not-published#{q}",
  }
  want_ifs.each do |name, want|
    got = (jobs[name] || {})["if"].to_s.strip
    problems << "#{name} if is not exactly #{want}: #{got}" unless got == want
  end
  jobs.each do |name, job|
    next if name == "mirror-preflight" || env.(job) != "release"
    problems << "#{name} holds the release environment without the release tag guard" unless job["if"].to_s.include?(release_guard)
  end
  problems << "publish has no environment: release" unless env.(pub) == "release"
  problems << "publish does not run on ubuntu-24.04" unless pub["runs-on"] == "ubuntu-24.04"
  problems << "publish timeout is not 15" unless pub["timeout-minutes"] == 15
  want_perms = { "contents" => "read", "id-token" => "write", "attestations" => "write" }
  problems << "publish permissions are not exactly #{want_perms.inspect}: #{pub["permissions"].inspect}" unless pub["permissions"] == want_perms
  %w[resolve mode build].each { |n| problems << "publish does not need #{n}" unless needs_of.("publish").include?(n) }
  problems << "publish needs mirror-preflight, which a release run skips" if needs_of.("publish").include?("mirror-preflight")
  pub_steps = steps_of.("publish")
  pub_checkout = pub_steps.find { |s| s["uses"].to_s.start_with?("actions/checkout@") }
  problems << "the publish checkout does not set persist-credentials: false" unless pub_checkout && (pub_checkout["with"] || {})["persist-credentials"] == false
  unpack_at = pub_steps.index { |s| s["run"].to_s.include?("handoff.sh unpack") }
  attest_at = pub_steps.index { |s| s["uses"].to_s.start_with?("actions/attest@") }
  token_at = pub_steps.index { |s| s["uses"].to_s.start_with?("actions/create-github-app-token@") }
  # A stage the publish would refuse is never attested, so a check-only run
  # of publish-mirror.sh sits between the token and the attestation
  check_at = pub_steps.index { |s| s["run"].to_s.include?("scripts/release/ios/publish-mirror.sh --check-only") }
  mirror_at = pub_steps.index { |s| s["run"].to_s.include?("scripts/release/ios/publish-mirror.sh") && !s["run"].to_s.include?("--check-only") }
  if check_at.nil?
    problems << "publish does not run publish-mirror.sh --check-only before the attestation"
  else
    s = pub_steps[check_at]
    e = s["env"] || {}
    run = s["run"].to_s
    problems << "the mirror check does not read the unpacked stage" unless run.include?(%q{publish-mirror.sh --check-only "$RUNNER_TEMP/release/stage" "$VERSION"})
    problems << "the mirror check VERSION is not needs.mode.outputs.version" unless e["VERSION"] == "${{ needs.mode.outputs.version }}"
    problems << "the mirror check SOURCE_COMMIT is not needs.resolve.outputs.sha" unless e["SOURCE_COMMIT"] == "${{ needs.resolve.outputs.sha }}"
    problems << "the mirror check GH_TOKEN is not the token step output" unless token_at && pub_steps[token_at]["id"] && e["GH_TOKEN"] == "${{ steps.#{pub_steps[token_at]["id"]}.outputs.token }}"
    problems << "the mirror check does not use shell: bash" unless s["shell"] == "bash"
    problems << "the mirror check does not name the runbook" unless run.include?("iOS bad-version runbook in DEVELOPMENT.md")
    problems << "the mirror check does not stop with an error on exit 2, 3, 4, or 5" unless run =~ /^\s*2\s*\|\s*3\s*\|\s*4\s*\|\s*5\)/ && run.include?("::error::")
  end
  if attest_at.nil?
    problems << "publish does not attest the zip with actions/attest"
  else
    sp = (pub_steps[attest_at]["with"] || {})["subject-path"]
    problems << "the attestation subject is not the unpacked zip: #{sp}" unless sp == "${{ runner.temp }}/release/stage/coproduct_ffi_uniffiFFI.xcframework.zip"
    problems << "the attestation does not come after the unpack" unless unpack_at && unpack_at < attest_at
    problems << "the attestation does not come right after the mirror check" unless check_at && attest_at == check_at + 1
    problems << "the attestation does not come right before the mirror publish" unless mirror_at && mirror_at == attest_at + 1
  end
  problems << "the mirror token is not minted right before the mirror check" unless token_at && check_at && token_at == check_at - 1
  problems << "the mirror token is not minted after the unpack" unless token_at && unpack_at && unpack_at < token_at
  if mirror_at.nil?
    problems << "publish does not run publish-mirror.sh"
  else
    s = pub_steps[mirror_at]
    e = s["env"] || {}
    run = s["run"].to_s
    problems << "the mirror publish VERSION is not needs.mode.outputs.version" unless e["VERSION"] == "${{ needs.mode.outputs.version }}"
    problems << "the mirror publish SOURCE_COMMIT is not needs.resolve.outputs.sha" unless e["SOURCE_COMMIT"] == "${{ needs.resolve.outputs.sha }}"
    problems << "the mirror publish GH_TOKEN is not the token step output" unless token_at && pub_steps[token_at]["id"] && e["GH_TOKEN"] == "${{ steps.#{pub_steps[token_at]["id"]}.outputs.token }}"
    problems << "the mirror publish does not use shell: bash" unless s["shell"] == "bash"
    problems << "the mirror publish does not read the unpacked stage" unless run.include?(%q{publish-mirror.sh "$RUNNER_TEMP/release/stage" "$VERSION"})
    problems << "the mirror publish does not stop retrying on exit 2, 3, 4, or 5" unless run =~ /^\s*2\s*\|\s*3\s*\|\s*4\s*\|\s*5\)/
    problems << "the mirror publish does not try 3 times, 15 seconds apart" unless run.include?("seq 1 3") && run.include?("sleep 15")
    problems << "the mirror publish does not name the runbook" unless run.include?("iOS bad-version runbook in DEVELOPMENT.md")
    problems << "the mirror publish does not give already-published a notice" unless run.include?("::notice") && run.include?("already-published")
    problems << "the mirror publish writes no job summary" unless run.include?("GITHUB_STEP_SUMMARY")
  end
  all_steps.each do |name, s|
    next if name == "publish"
    problems << "a step in #{name} runs publish-mirror.sh" if s.to_s.include?("publish-mirror.sh")
  end

  # The simulator jobs run the pinned Xcode, boot early and wait before use,
  # and install Dart. Only the build installs Rust
  xcode = "sudo xcode-select -s /Applications/Xcode_26.5.app"
  dart_pin = "dart-lang/setup-dart@6afc89df92d6eb3834022f73cd65adc8cdfcb92d"
  start_boot = %q{scripts/release/ios/boot-sim.sh --no-wait com.apple.CoreSimulator.SimRuntime.iOS-26-5 "iPhone 17"}
  %w[build confirm].each do |name|
    job = jobs[name] || {}
    st = steps_of.(name)
    problems << "#{name} does not run on macos-26" unless job["runs-on"] == "macos-26"
    problems << "#{name} has no if naming needs.mode.outputs.mode" if name == "confirm" && !job["if"].to_s.include?("needs.mode.outputs.mode")
    x = st.index { |s| s["run"].to_s.strip == xcode }
    problems << "#{name} does not select Xcode 26.5" if x.nil?
    problems << "#{name} does not install Dart with the pinned setup-dart" unless st.any? { |s| s["uses"].to_s.start_with?(dart_pin) }
    rust = st.any? { |s| s["run"].to_s.include?("rustup toolchain install") }
    problems << "build does not install Rust from rust-toolchain.toml" if name == "build" && !rust
    problems << "confirm installs Rust" if name == "confirm" && rust
    b = st.index { |s| s["run"].to_s.include?(start_boot) }
    problems << "#{name} does not start the simulator boot with boot-sim.sh --no-wait" if b.nil?
    problems << "#{name} starts the boot before it selects Xcode" if b && x && b < x
    sim = st.find { |s| s["id"] == "sim" }
    if sim.nil?
      problems << "#{name} has no step with id: sim that waits for the simulator"
    else
      problems << "the #{name} sim step does not wait with boot-sim.sh" unless sim["run"].to_s.include?(start_boot.sub("--no-wait ", ""))
      problems << "the #{name} sim step has no timeout-minutes" unless sim["timeout-minutes"].to_s =~ /\A\d+\z/
    end
    main = st.find { |s| s["run"].to_s.include?(name == "build" ? "scripts/release/ios/release.sh" : "scripts/release/ios/confirm.sh") }
    if main.nil?
      problems << "#{name} does not run its release script"
    else
      e = main["env"] || {}
      problems << "the #{name} script does not take the UDID from the sim step" unless e["COPRODUCT_IOS_SIM_UDID"] == "${{ steps.sim.outputs.udid }}"
      problems << "the #{name} script does not set COPRODUCT_IOS_LAUNCH_TIMEOUT: 180" unless e["COPRODUCT_IOS_LAUNCH_TIMEOUT"].to_s == "180"
      problems << "the #{name} sim step does not come before its script" unless sim && st.index(sim) < st.index(main)
      logs = st.find do |s|
        s["uses"].to_s.start_with?("actions/upload-artifact@") && s["if"].to_s.strip == "failure()" &&
          (s["with"] || {})["path"] == e["COPRODUCT_IOS_LOG_DIR"] && (s["with"] || {})["retention-days"] == 14
      end
      problems << "#{name} has no COPRODUCT_IOS_LOG_DIR under ${{ runner.temp }}" unless e["COPRODUCT_IOS_LOG_DIR"].to_s.start_with?("${{ runner.temp }}/")
      problems << "#{name} does not upload COPRODUCT_IOS_LOG_DIR for 14 days when it fails" if logs.nil?
    end
  end
  rel = steps_of.("build").find { |s| s["run"].to_s.include?("scripts/release/ios/release.sh") }
  if rel
    e = rel["env"] || {}
    problems << "release.sh does not get the mode and version" unless e["MODE"] == "${{ needs.mode.outputs.mode }}" && e["VERSION"] == "${{ needs.mode.outputs.version }}"
    problems << "release.sh does not set COPRODUCT_IOS_VERSION in release mode" unless rel["run"].to_s.include?(%q{export COPRODUCT_IOS_VERSION="$VERSION"})
    problems << "build does not need mode" unless needs_of.("build").include?("mode")
  end
  cf = steps_of.("confirm").find { |s| s["run"].to_s.include?("scripts/release/ios/confirm.sh") }
  problems << "confirm.sh does not get the mode version" unless cf && (cf["env"] || {})["VERSION"] == "${{ needs.mode.outputs.version }}" && cf["run"].to_s.include?(%q{confirm.sh "$VERSION"})
  problems << "confirm does not install Node" unless steps_of.("confirm").any? { |s| s["uses"].to_s.start_with?("actions/setup-node@") }
  problems << "confirm does not need publish" unless needs_of.("confirm").include?("publish")

  # The build uploads the one tar it packed, unarchived and named only by its
  # file, so a download by that name gets exactly that file
  pack = steps_of.("build").find { |s| s["run"].to_s.include?("handoff.sh pack") }
  if pack.nil?
    problems << "build runs no handoff.sh pack"
  else
    out = ((jobs["build"] || {})["outputs"] || {})["sha256"].to_s
    problems << "build output sha256 does not come from the handoff.sh pack step" unless pack["id"] && out == "${{ steps.#{pack["id"]}.outputs.sha256 }}"
    problems << "the pack does not read the release stage into ios-stage.tar" unless pack["run"].to_s.include?(%q{scripts/release/ios/handoff.sh pack "$RUNNER_TEMP/ios-release/stage" "$RUNNER_TEMP/ios-stage.tar"})
  end
  uploads = all_steps.select { |_, s| s["uses"].to_s.start_with?("actions/upload-artifact@") }
  tar_uploads = uploads.select { |_, s| s.to_s.include?("ios-stage.tar") }
  if tar_uploads.length != 1
    problems << "#{tar_uploads.length} steps upload ios-stage.tar, not exactly one"
  else
    name, s = tar_uploads.first
    w = s["with"] || {}
    problems << "the tar is uploaded from #{name}, not build" unless name == "build"
    problems << "the tar upload path is not exactly ${{ runner.temp }}/ios-stage.tar: #{w["path"]}" unless w["path"] == "${{ runner.temp }}/ios-stage.tar"
    problems << "the tar upload does not set archive: false" unless w["archive"] == false
    problems << "the tar upload sets name:, which archive: false ignores" if w.key?("name")
    problems << "the tar upload does not fail when the file is missing" unless w["if-no-files-found"] == "error"
    problems << "the tar upload runs under an if" if s.key?("if")
  end
  downloads = all_steps.select { |_, s| s["uses"].to_s.start_with?("actions/download-artifact@") }
  problems << "the jobs that download are not exactly publish: #{downloads.map(&:first).inspect}" unless downloads.map(&:first) == ["publish"]
  downloads.each do |name, s|
    w = s["with"] || {}
    problems << "a download in #{name} does not request exactly name: ios-stage.tar" unless w["name"] == "ios-stage.tar" && !w.key?("pattern")
    problems << "a download in #{name} does not go to ${{ runner.temp }}/handoff" unless w["path"] == "${{ runner.temp }}/handoff"
  end
  want_unpack = %q{scripts/release/ios/handoff.sh unpack "$RUNNER_TEMP/handoff/ios-stage.tar" "$STAGE_SHA256" "$RUNNER_TEMP/release"}
  unpacks = all_steps.select { |_, s| s["run"].to_s.include?("handoff.sh unpack") }
  problems << "the jobs that unpack are not exactly publish: #{unpacks.map(&:first).inspect}" unless unpacks.map(&:first) == ["publish"]
  unpacks.each do |name, s|
    problems << "the unpack in #{name} is not exactly #{want_unpack}" unless s["run"].to_s.lines.map(&:strip).include?(want_unpack)
    problems << "the unpack in #{name} does not read STAGE_SHA256 from the build output" unless (s["env"] || {})["STAGE_SHA256"] == "${{ needs.build.outputs.sha256 }}"
  end
  all_steps.each do |name, s|
    problems << "#{name} extracts a tar outside handoff.sh" if s["run"].to_s =~ /\btar\s+-?x/
  end

  # No cache can carry a binary from one run into another, and every action is
  # pinned to a commit, the same one the other release workflows pin
  all_steps.each do |name, s|
    u = s["uses"].to_s
    next if u.empty?
    problems << "#{name} uses a cache: #{u}" if u.start_with?("actions/cache") || u.start_with?("Swatinem/rust-cache")
    problems << "#{name} uses an action not pinned to a 40-character SHA: #{u}" unless u =~ /\A[\w.-]+\/[\w.\/-]+@[0-9a-f]{40}\z/
  end
  others = %w[.github/workflows/publish.yml .github/workflows/publish-flutter.yml].flat_map { |f| File.read(f).scan(/uses:\s*([\w.\/-]+)@([0-9a-f]{40})/) }.to_h
  all_steps.each do |name, s|
    action, sha = s["uses"].to_s.split("@", 2)
    next unless action && others.key?(action)
    problems << "#{name} pins #{action} to #{sha}, not #{others[action]} as the other release workflows do" unless sha == others[action]
  end
  uses_lines = raw.lines.map(&:strip).select { |l| l =~ /\A(- )?uses:/ }
  uses_lines.each { |l| problems << "a uses line has no version comment: #{l}" unless l =~ /@[0-9a-f]{40} # v\d/ }

  mv = "${{ needs.mode.outputs.version }}"
  fr = steps_of.("finish-release").find { |s| s["run"].to_s.include?("gh release edit") }
  if fr.nil?
    problems << "finish-release runs no gh release edit"
  else
    problems << "finish-release does not set --draft=false --title \"ios: v$VERSION\"" unless fr["run"].to_s.include?("--draft=false --title \"ios: v$VERSION\"")
    problems << "finish-release VERSION is not the mode version" unless (fr["env"] || {})["VERSION"] == mv
  end
  problems << "finish-release does not need confirm" unless needs_of.("finish-release").include?("confirm")
  mnp = steps_of.("mark-not-published").find { |s| s["run"].to_s.include?("gh release edit") }
  problems << "mark-not-published does not set the not-published title" unless mnp && mnp["run"].to_s.include?("--title \"ios: v$VERSION (not published)\"")
  problems << "mark-not-published does not need summary" unless needs_of.("mark-not-published") == ["summary"]
  docs = steps_of.("release-docs").find { |s| s["run"].to_s.include?("sdk-docs-release.yml/dispatches") }
  if docs.nil?
    problems << "release-docs dispatches no sdk-docs-release.yml"
  else
    run = docs["run"].to_s
    problems << "release-docs does not pass sdk=ios" unless run.include?("-f \x27inputs[sdk]=ios\x27")
    problems << "release-docs does not pass the version" unless run.include?("-f \"inputs[version]=$VERSION\"")
    problems << "release-docs VERSION is not the mode version" unless (docs["env"] || {})["VERSION"] == mv
    problems << "release-docs does not watch the run" unless run.include?("gh run watch")
  end
  problems << "release-docs does not need finish-release" unless needs_of.("release-docs").include?("finish-release")
  %w[finish-release release-docs mark-not-published].each do |name|
    problems << "#{name} has no environment: release" unless jobs[name] && env.(jobs[name]) == "release"
  end
  %w[publish confirm finish-release release-docs].each do |name|
    problems << "#{name} has no if naming needs.mode.outputs.mode" unless jobs[name] && jobs[name]["if"].to_s.include?("needs.mode.outputs.mode")
  end

  # The summary decides the result of the run, so a job left out of its needs
  # could fail without failing the run
  summary = jobs["summary"] || {}
  problems << "summary declares an environment" if summary.key?("environment")
  problems << "summary if is not always()" unless summary["if"].to_s.strip == "always()"
  problems << "summary does not run checks-result.sh" unless steps_of.("summary").any? { |s| s["run"].to_s.include?("scripts/release/checks-result.sh") }
  fin = steps_of.("summary").find { |s| s["run"].to_s.include?("scripts/release/ios/finalize.mjs") }
  if fin.nil?
    problems << "summary does not run the iOS finalize.mjs"
  else
    e = fin["env"] || {}
    want = { "MODE" => "${{ needs.mode.outputs.mode }}", "NEEDS" => "${{ toJSON(needs) }}", "VERSION" => mv, "GH_TOKEN" => "${{ github.token }}" }
    problems << "the finalize env is not exactly #{want.inspect}: #{e.inspect}" unless e == want
    problems << "the finalize step has no id: finalize" unless fin["id"] == "finalize"
  end
  problems << "summary output action is not the finalize output" unless summary.dig("outputs", "action") == "${{ steps.finalize.outputs.action }}"
  (jobs.keys - %w[summary mark-not-published] - needs_of.("summary")).each { |name| problems << "summary does not need #{name}" }
  (needs_of.("summary") - jobs.keys).each { |name| problems << "summary needs #{name}, which does not exist" }

  # Every step that pipes runs under bash, whose pipefail lets a failure
  # anywhere in the pipe fail the step
  all_steps.each do |name, s|
    run = s["run"].to_s
    next unless run.gsub("||", "") =~ /\|/
    problems << "a step in #{name} pipes without shell: bash: #{label.(s)}" unless s["shell"] == "bash"
  end
  # Expressions reach a shell only through env, never spliced into the script
  all_steps.each do |name, s|
    problems << "a run script in #{name} contains ${{ }}: #{label.(s)}" if s["run"].to_s.include?("${{")
  end
  puts problems
' "$iwf" 2>&1); then
  echo "FAIL $iwf: could not parse: $ios"; fails=$((fails + 1))
elif [ -z "$ios" ]; then
  echo "ok   $iwf: publishes only on the mode decision, from the one gated tar, with the only mirror token that can write"
else
  while IFS= read -r line; do echo "FAIL $iwf: $line"; done <<< "$ios"
  fails=$((fails + 1))
fi

# Only these secrets exist for the release workflows, so any other name reads
# as empty and fails at run time instead of here
allowed=' RELEASE_APP_CLIENT_ID RELEASE_APP_KEY DISPATCH_APP_CLIENT_ID DISPATCH_APP_KEY SDK_CORE_TRIGGER_APP_CLIENT_ID SDK_CORE_TRIGGER_APP_KEY SLACK_SDK_RELEASE_ALERTS_WEBHOOK GITHUB_TOKEN '
for f in .github/workflows/publish.yml .github/workflows/publish-flutter.yml .github/workflows/publish-ios.yml .github/workflows/release-please.yml .github/workflows/core-trigger.yml .github/workflows/release-alerts.yml; do
  if [ ! -f "$f" ]; then
    echo "FAIL $f: does not exist"; fails=$((fails + 1)); continue
  fi
  unknown=''
  for name in $(grep -o -E 'secrets\.[A-Za-z0-9_]+' "$f" | sed 's/^secrets\.//' | sort -u); do
    case "$allowed" in
      *" $name "*) ;;
      *) unknown="${unknown:+$unknown, }$name" ;;
    esac
  done
  if [ -z "$unknown" ]; then
    echo "ok   $f: every secret it reads exists"
  else
    echo "FAIL $f: reads secrets that do not exist: $unknown"; fails=$((fails + 1))
  fi
done

# release-please opens release PRs and tags on a push to main, then starts
# each package's publish workflow on its new tag. A manual run re-dispatches an
# existing tag, and only to the workflow its tag prefix names
rp=.github/workflows/release-please.yml
if ! rpout=$(ruby -ryaml -e '
  wf = YAML.load_file(ARGV[0])
  q = "\x27"
  problems = []
  # The job asks for its token permissions through the App, so GITHUB_TOKEN
  # holds none
  problems << "top-level permissions is not {}" unless wf.key?("permissions") && wf["permissions"] == {}
  pin = "googleapis/release-please-action@45996ed1f6d02564a971a2fa1b5860e934307cf7"
  steps = (wf["jobs"] || {}).values.flat_map { |j| j["steps"] || [] }
  rp_steps = steps.select { |s| s["uses"].to_s.start_with?("googleapis/release-please-action@") }
  problems << "runs no release-please-action" if rp_steps.empty?
  rp_steps.each do |s|
    problems << "release-please-action is not pinned to the v5.0.0 SHA: #{s["uses"]}" unless s["uses"] == pin
    problems << "the release-please step has no id: rp" unless s["id"] == "rp"
    # A manual run only re-dispatches, so it must never cut a release
    problems << "the release-please step does not run only on push" unless s["if"].to_s.strip == "github.event_name == #{q}push#{q}"
  end
  token_steps = steps.select { |s| s["uses"].to_s.start_with?("actions/create-github-app-token@") }
  by_id = token_steps.to_h { |s| [s["id"], s] }
  perms = ->(s) { (s["with"] || {}).select { |k, _| k.start_with?("permission-") } }
  ref = ->(text) { text.to_s[/\A\$\{\{\s*steps\.([A-Za-z0-9_-]+)\.outputs\.token\s*\}\}\z/, 1] }
  rp_ids = rp_steps.map { |r| ref.((r["with"] || {})["token"]) }
  # release-please-action is third-party code, so its token cannot start
  # workflows
  rp_steps.each do |s|
    tok = by_id[ref.((s["with"] || {})["token"])]
    if tok.nil?
      problems << "the release-please token does not come from an App token step"
      next
    end
    want = { "permission-contents" => "write", "permission-pull-requests" => "write", "permission-issues" => "write" }
    problems << "the release-please token permissions are not exactly #{want.inspect}: #{perms.(tok).inspect}" unless perms.(tok) == want
  end
  packages = [
    { "path" => "sdks/react-native/coproduct", "workflow" => "publish.yml", "prefix" => "react-native-v" },
    { "path" => "sdks/flutter/coproduct", "workflow" => "publish-flutter.yml", "prefix" => "flutter-v" },
    { "path" => "sdks/ios", "workflow" => "publish-ios.yml", "prefix" => "ios-v" },
  ]
  packages.each do |pkg|
    path, workflow, prefix = pkg.values_at("path", "workflow", "prefix")
    dispatch = steps.select { |s| s["run"].to_s.include?("actions/workflows/#{workflow}/dispatches") }
    problems << "no step dispatches #{workflow}" if dispatch.empty?
    problems << "more than one step dispatches #{workflow}" if dispatch.length > 1
    dispatch.each do |s|
      cond = s["if"].to_s.strip
      # always() lets a release-please step that fails after reporting its
      # release still dispatch. A manual run dispatches only the workflow its
      # tag prefix names, so it never starts the publish of the other package
      want_cond = "always() && (steps.rp.outputs[#{q}#{path}--release_created#{q}] == #{q}true#{q} || " \
        "(github.event_name == #{q}workflow_dispatch#{q} && startsWith(inputs.tag, #{q}#{prefix}#{q})))"
      problems << "the #{workflow} dispatch if is not exactly #{want_cond}: #{cond}" unless cond == want_cond
      # On a push the tag comes from the output for this package, never another
      want_tag = "${{ github.event_name == #{q}workflow_dispatch#{q} && inputs.tag || steps.rp.outputs[#{q}#{path}--tag_name#{q}] }}"
      tag_src = (s["env"] || {})["TAG"].to_s
      problems << "the #{workflow} dispatch TAG is not exactly #{want_tag}: #{tag_src}" unless tag_src == want_tag
      run = s["run"].to_s
      # The publish workflow releases only on a tag ref, so the tag must be the
      # ref and never an input
      problems << "the #{workflow} dispatch does not pass ref=\"$TAG\"" unless run.include?("ref=\"$TAG\"")
      problems << "the #{workflow} dispatch sends an inputs[ field" if run.include?("inputs[")
      problems << "the #{workflow} dispatch does not check the tag format" unless run.include?("^#{prefix}[0-9]+\\.[0-9]+\\.[0-9]+$")
      # An unchecked tag could carry a newline into a workflow command, so the
      # format check comes first and nothing prints the raw value before it
      lines = run.lines
      check = lines.index { |l| l.include?("^#{prefix}[0-9]+") }
      if check
        lines[0...check].each { |l| problems << "the #{workflow} dispatch uses TAG before checking its format: #{l.strip}" if l.include?("TAG") }
        lines[(check + 1)..].take_while { |l| l.strip != "fi" }.each do |l|
          problems << "the #{workflow} dispatch prints an unchecked TAG without printf %q: #{l.strip}" if l.include?("TAG") && !l.include?("%q")
        end
      end
      # A second token that can only start workflows goes to the dispatch step
      # alone, minted just before it under the same condition
      id = ref.((s["env"] || {})["GH_TOKEN"])
      tok = by_id[id]
      if tok.nil?
        problems << "the #{workflow} dispatch token does not come from an App token step"
        next
      end
      want = { "permission-actions" => "write", "permission-contents" => "read" }
      problems << "the #{workflow} dispatch token permissions are not exactly #{want.inspect}: #{perms.(tok).inspect}" unless perms.(tok) == want
      problems << "the #{workflow} dispatch shares the release-please token" if rp_ids.include?(id)
      problems << "the #{workflow} dispatch token step does not run under the dispatch condition" unless tok["if"].to_s.strip == cond
      problems << "the #{workflow} dispatch token step is not the step just before the dispatch" unless steps.index(tok) == steps.index(s) - 1
      # The publish workflows release only for this App, so the dispatch token
      # is minted from it
      problems << "the #{workflow} dispatch token is not minted from the release App" unless (tok["with"] || {})["client-id"] == "${{ secrets.RELEASE_APP_CLIENT_ID }}"
      others = steps.reject { |o| o.equal?(s) }.select { |o| o.to_s.include?("steps.#{id}.outputs.token") }
      problems << "a step other than the #{workflow} dispatch uses its token" unless others.empty?
    end
  end
  # The Flutter pair follows the React Native pair, so the React Native steps
  # keep the order they had before Flutter joined
  rn = steps.index { |s| s["run"].to_s.include?("actions/workflows/publish.yml/dispatches") }
  fl_token = steps.index { |s| s["id"] == "flutter-dispatch-token" }
  problems << "the Flutter dispatch token step does not come right after the React Native dispatch" unless rn && fl_token == rn + 1
  # The iOS pair follows the Flutter pair, so neither earlier pair moves
  fl = steps.index { |s| s["run"].to_s.include?("actions/workflows/publish-flutter.yml/dispatches") }
  ios_token = steps.index { |s| s["id"] == "ios-dispatch-token" }
  problems << "the iOS dispatch token step does not come right after the Flutter dispatch" unless fl && ios_token == fl + 1
  # A manual run whose tag has neither prefix starts nothing, so it must fail
  # rather than end green
  want_refuse = "github.event_name == #{q}workflow_dispatch#{q} && !startsWith(inputs.tag, #{q}react-native-v#{q}) && !startsWith(inputs.tag, #{q}flutter-v#{q}) && !startsWith(inputs.tag, #{q}ios-v#{q})"
  refuse = steps.find { |s| s["if"].to_s.strip == want_refuse }
  problems << "no step fails a manual run whose tag has no known prefix" unless refuse && refuse["run"].to_s =~ /^\s*exit 1\s*$/
  problems << "the refuse step does not name ios-v1.2.3" unless refuse && refuse["run"].to_s.include?("ios-v1.2.3")
  # Expressions reach a shell only through env, never spliced into the script
  steps.each do |s|
    problems << "a run script contains ${{ }}: #{s["name"] || s["id"] || s["run"].to_s.lines.first}" if s["run"].to_s.include?("${{")
  end
  puts problems
' "$rp" 2>&1); then
  echo "FAIL $rp: could not parse: $rpout"; fails=$((fails + 1))
elif [ -z "$rpout" ]; then
  echo "ok   $rp: release-please is pinned and dispatches each publish workflow on its tag ref"
else
  while IFS= read -r line; do echo "FAIL $rp: $line"; done <<< "$rpout"
  fails=$((fails + 1))
fi

# The iOS PR jobs run on macOS runners, so each has a time limit. Most other
# PR jobs have none, so pr-checks.yml stays out of the loop at the top
pc=.github/workflows/pr-checks.yml
if ! pcout=$(ruby -ryaml -e '
  wf = YAML.load_file(ARGV[0])
  q = "\x27"
  jobs = wf["jobs"] || {}
  problems = []
  steps_of = ->(name) { (jobs[name] || {})["steps"] || [] }
  %w[ios ios-release-archive].each do |name|
    job = jobs[name]
    if job.nil?
      problems << "there is no #{name} job"
      next
    end
    problems << "#{name} has no timeout-minutes" unless job["timeout-minutes"].is_a?(Integer)
    problems << "#{name} does not run on macos-26" unless job["runs-on"] == "macos-26"
    problems << "#{name} is not in all.needs" unless Array((jobs["all"] || {})["needs"]).include?(name)
    problems << "#{name} does not need select" unless Array(job["needs"]).include?("select")
    steps_of.(name).each do |s|
      u = s["uses"].to_s
      problems << "#{name} uses an action not pinned to a full SHA: #{u}" unless u.empty? || u =~ /@[0-9a-f]{40}\z/
      problems << "a #{name} run script contains ${{ }}: #{s["name"] || s["run"].to_s.lines.first}" if s["run"].to_s.include?("${{")
    end
  end
  # The archive job covers the iOS release PR, so the ios job skips it
  want_ios_if = "needs.select.outputs.ios == #{q}true#{q} && github.head_ref != #{q}release-please--branches--main--components--ios#{q}"
  problems << "ios if is not exactly #{want_ios_if}: #{(jobs["ios"] || {})["if"]}" unless (jobs["ios"] || {})["if"].to_s.strip == want_ios_if

  # The selection patterns are read out of the pick script and run against
  # sample paths, so a pattern that drifts fails here by behavior
  pick_steps = steps_of.("select")
  pick = pick_steps.find { |s| s["id"] == "pick" } || {}
  pick_run = pick["run"].to_s
  problems << "select does not output ios_sdk from the pick step" unless ((jobs["select"] || {})["outputs"] || {})["ios_sdk"] == "${{ steps.pick.outputs.ios_sdk }}"
  problems << "the pick step does not write ios_sdk" unless pick_run.include?(%q{echo "ios_sdk=$ios_sdk"})
  pattern_of = ->(marker) do
    line = pick_run.lines.find { |l| l.include?(marker) }
    line && line[/grep -qE \x27([^\x27]+)\x27/, 1]
  end
  sdk_re = pattern_of.("then ios_sdk=true")
  want_sdk_re = %q{^(sdks/ios/(Sources|Tests)/|sdks/ios/Package\.swift$|core/|ffi/coproduct-ffi-uniffi/|Cargo\.(lock|toml)$|rust-toolchain\.toml$|scripts/package/ios-build-xcframework\.sh$)}
  problems << "the ios_sdk pattern is not exactly #{want_sdk_re}: #{sdk_re}" unless sdk_re == want_sdk_re
  pipe_re = pattern_of.("then ios_pipeline=true")
  pipe_line = pick_run.lines.find { |l| l.include?("then ios_pipeline=true") }.to_s
  filter_line = pick_run.lines.find { |l| l =~ /^\s*pipeline_changed=/ }.to_s
  filter_re = filter_line[/grep -vE \x27([^\x27]+)\x27/, 1]
  if pipe_re.nil? || filter_re.nil?
    problems << "the ios_pipeline pattern or its test and docs filter is missing"
  else
    problems << "ios_pipeline is not read from the filtered list" unless pipe_line.include?(%q{"$pipeline_changed"})
    picks = ->(path) { path !~ Regexp.new(filter_re) && path =~ Regexp.new(pipe_re) ? true : false }
    {
      "scripts/release/ios/gates.sh" => true,
      "scripts/package/ios-release-xcframework.sh" => true,
      "scripts/package/ios-spm-fixture.sh" => true,
      "consumer-tests/ios/CoproductConsumerIOS/x.swift" => true,
      "sdks/ios/Package.swift" => true,
      "sdks/ios/Framework/Info.plist" => true,
      "scripts/package/ios-build-xcframework.sh" => false,
      "scripts/acceptance/fixture.dart" => false,
      ".github/workflows/publish-ios.yml" => false,
      "scripts/release/ios/gates.test.sh" => false,
      "scripts/release/ios/manifest.test.mjs" => false,
      "scripts/release/ios/README.md" => false,
      "sdks/ios/Framework/README.md" => false,
    }.each do |path, want|
      problems << "ios_pipeline #{want ? "does not pick" : "picks"} #{path}" unless picks.(path) == want
    end
  end

  # Only the SDK steps wait on ios_sdk, so a script or manifest change skips
  # the Rust build and the simulator
  sdk_if = "needs.select.outputs.ios_sdk == #{q}true#{q}"
  ios_all = steps_of.("ios")
  {
    "rustup toolchain install" => ->(s) { s["run"].to_s.include?("rustup toolchain install") },
    "the rust cache" => ->(s) { s["uses"].to_s.start_with?("Swatinem/rust-cache@") },
    "the xcframework build" => ->(s) { s["run"].to_s.include?("scripts/package/ios-build-xcframework.sh") },
    "the simulator boot" => ->(s) { s["run"].to_s.include?("boot-sim.sh --no-wait") },
    "the simulator wait" => ->(s) { s["id"] == "sim" },
    "xcodebuild test" => ->(s) { s["run"].to_s.include?("xcodebuild test") },
  }.each do |label, match|
    st = ios_all.find(&match)
    problems << "the ios job has no step for #{label}" if st.nil?
    problems << "the ios step for #{label} is not gated on exactly #{sdk_if}: #{st && st["if"]}" if st && st["if"].to_s.strip != sdk_if
  end
  tests = ios_all.find { |s| s["run"].to_s.include?("release script tests") || s["name"].to_s.include?("release script tests") }
  priv = ios_all.find { |s| s["run"].to_s.include?("scripts/release/ios/privacy-check.sh") }
  problems << "the ios privacy check is gated on ios_sdk" if priv.nil? || priv["if"].to_s.include?("ios_sdk")
  if tests.nil?
    problems << "the ios job does not run the macOS-only release script tests"
  else
    problems << "the ios script tests are gated on ios_sdk" if tests["if"].to_s.include?("ios_sdk")
    trun = tests["run"].to_s
    want_loop = "for t in confirm stage-mirror privacy-check; do"
    problems << "the ios script tests do not loop over exactly confirm, stage-mirror, and privacy-check" unless trun.include?(want_loop) && trun.include?(%q{scripts/release/ios/$t.test.sh})
    problems << "the ios script tests run a test test-all.sh already runs" if trun =~ /handoff|publish-mirror|\*\.test\.sh/
  end
  # The unit tests run on the simulator the wait step booted, named by UDID
  ios_steps = steps_of.("ios")
  sim = ios_steps.find { |s| s["id"] == "sim" }
  if sim.nil? || !sim["run"].to_s.include?("scripts/release/ios/boot-sim.sh")
    problems << "the ios job has no sim step that waits on boot-sim.sh"
  elsif !sim["run"].to_s.include?(%q(echo "udid=$udid" >> "$GITHUB_OUTPUT"))
    problems << "the ios sim step does not write the udid output"
  end
  unit = ios_steps.find { |s| s["run"].to_s.include?("xcodebuild test") }
  if unit.nil?
    problems << "the ios job does not run xcodebuild test"
  else
    problems << "the ios unit tests do not take UDID from the sim step" unless (unit["env"] || {})["UDID"] == "${{ steps.sim.outputs.udid }}"
    problems << "the ios unit tests do not target the simulator by id" unless unit["run"].to_s.include?(%q(-destination "platform=iOS Simulator,id=$UDID"))
  end
  # The release archive is the publish build, which uses no cache
  archive = steps_of.("ios-release-archive")
  problems << "ios-release-archive uses a cache" if archive.any? { |s| s["uses"].to_s =~ %r{\A(actions/cache|Swatinem/rust-cache)@} }
  rel = archive.find { |s| s["run"].to_s.include?("scripts/release/ios/release.sh") }
  if rel.nil?
    problems << "ios-release-archive does not run scripts/release/ios/release.sh"
  else
    problems << "ios-release-archive does not take the UDID from the sim step" unless (rel["env"] || {})["COPRODUCT_IOS_SIM_UDID"] == "${{ steps.sim.outputs.udid }}"
  end
  arch_if = (jobs["ios-release-archive"] || {})["if"].to_s
  problems << "ios-release-archive does not run on the iOS release PR" unless arch_if.include?("github.head_ref == #{q}release-please--branches--main--components--ios#{q}")
  problems << "ios-release-archive does not run on pipeline changes" unless arch_if.include?("needs.select.outputs.ios_pipeline == #{q}true#{q}")
  problems << "ios-release-archive runs for forks" unless arch_if.include?("github.event.pull_request.head.repo.full_name == github.repository")
  # The isolation check reads the head branch only through env
  iso = steps_of.("identity").find { |s| s["run"].to_s.include?("scripts/release/sdk-isolation-check.sh") }
  if iso.nil?
    problems << "the identity job does not run sdk-isolation-check.sh"
  else
    problems << "the isolation check does not get HEAD_REF from github.head_ref" unless (iso["env"] || {})["HEAD_REF"] == "${{ github.head_ref }}"
    problems << "the isolation check run script contains ${{ }}" if iso["run"].to_s.include?("${{")
  end
  # An edit must not restart the full suite, so the checks that read the
  # title live in pr-title.yml
  types = ((wf["on"] || wf[true] || {})["pull_request"] || {})["types"]
  problems << "pull_request types are not opened, synchronize, and reopened: #{types.inspect}" unless types == %w[opened synchronize reopened]
  %w[title core].each { |name| problems << "the #{name} job belongs in pr-title.yml" if jobs.key?(name) }
  # A needs entry naming a missing job makes GitHub reject the whole workflow
  all_needs = Array((jobs["all"] || {})["needs"])
  all_needs.each { |name| problems << "all needs #{name}, which is not a job" unless jobs.key?(name) }
  # A job missing from all.needs could fail without blocking the merge
  (jobs.keys - %w[all] - all_needs).each { |name| problems << "all does not need #{name}" }
  puts problems
' "$pc" 2>&1); then
  echo "FAIL $pc: could not parse: $pcout"; fails=$((fails + 1))
elif [ -z "$pcout" ]; then
  echo "ok   $pc: ignores edits, the iOS jobs are timed and pinned, and every check is wired in"
else
  while IFS= read -r line; do echo "FAIL $pc: $line"; done <<< "$pcout"
  fails=$((fails + 1))
fi

# The core trigger bot runs on pull_request_target with secrets in reach, so
# PR code never runs, the App token reaches only the push, and every
# expression reaches a shell only through env
cf=.github/workflows/core-trigger.yml
if [ ! -f "$cf" ]; then
  echo "FAIL $cf: does not exist"; fails=$((fails + 1))
elif ! ctout=$(ruby -ryaml -e '
  wf = YAML.load_file(ARGV[0])
  raw = File.read(ARGV[0])
  q = "\x27"
  problems = []
  # Psych reads a bare on: key as true
  on = wf["on"] || wf[true] || {}
  if on.is_a?(Hash) && on.keys == ["pull_request_target"]
    prt = on["pull_request_target"] || {}
    problems << "pull_request_target types are not opened, synchronize, reopened, and edited: #{prt["types"].inspect}" unless prt["types"] == %w[opened synchronize reopened edited]
    problems << "pull_request_target branches are not main only: #{prt["branches"].inspect}" unless prt["branches"] == ["main"]
  else
    problems << "on is not exactly pull_request_target: #{on.inspect}"
  end
  want_perms = { "contents" => "read", "pull-requests" => "write" }
  problems << "top-level permissions are not exactly #{want_perms.inspect}: #{wf["permissions"].inspect}" unless wf["permissions"] == want_perms
  # The bot push fires synchronize while its own run is going, and canceling
  # that run would lose the comment
  want_conc = { "group" => "core-trigger-${{ github.event.pull_request.number }}", "cancel-in-progress" => false }
  problems << "concurrency is not exactly #{want_conc.inspect}: #{wf["concurrency"].inspect}" unless wf["concurrency"] == want_conc
  # Workflow or job env would put a value in every step, and job permissions
  # would replace the read-only default token, so neither level has them
  problems << "the workflow sets env" if wf.key?("env")
  want_top = ["name", true, "permissions", "concurrency", "jobs"]
  problems << "the workflow keys are not exactly name, on, permissions, concurrency, and jobs: #{wf.keys.inspect}" unless wf.keys.sort_by(&:to_s) == want_top.sort_by(&:to_s)
  jobs = wf["jobs"] || {}
  problems << "the jobs are not exactly trigger: #{jobs.keys.inspect}" unless jobs.keys == ["trigger"]
  job = jobs["trigger"] || {}
  problems << "the trigger job sets env" if job.key?("env")
  problems << "the trigger job sets permissions: #{job["permissions"].inspect}" if job.key?("permissions")
  want_job = %w[name if runs-on environment timeout-minutes steps]
  problems << "the trigger job keys are not exactly #{want_job.join(", ")}: #{job.keys.inspect}" unless job.keys.sort == want_job.sort
  # The bot push fires synchronize again, so the run it starts is skipped
  want_if = "github.event.pull_request.head.repo.full_name == github.repository && github.event.pull_request.state == #{q}open#{q} && github.event.pull_request.user.login != #{q}dependabot[bot]#{q} && github.actor != #{q}coproduct-sdk-core-trigger[bot]#{q}"
  problems << "the trigger job if is not exactly #{want_if}: #{job["if"]}" unless job["if"].to_s.strip == want_if
  want_env = { "name" => "sdk-core-trigger", "deployment" => false }
  problems << "the trigger job environment is not exactly #{want_env.inspect}: #{job["environment"].inspect}" unless job["environment"] == want_env
  steps = job["steps"] || []
  label = ->(s) { s["name"] || s["id"] || s["uses"] || s["run"].to_s.lines.first.to_s.strip }

  # Checkouts never leave a credential in either tree
  checkouts = steps.select { |s| s["uses"].to_s.start_with?("actions/checkout@") }
  problems << "there are not exactly two checkouts: #{checkouts.length}" unless checkouts.length == 2
  checkouts.each do |s|
    problems << "a checkout does not set persist-credentials: false: #{(s["with"] || {})["path"]}" unless (s["with"] || {})["persist-credentials"] == false
  end
  trusted = checkouts.find { |s| (s["with"] || {})["path"] == "trusted" }
  # Exact inputs, so neither checkout can switch repository, ref, or submodules
  if trusted.nil?
    problems << "no checkout has path: trusted"
  else
    want = { "path" => "trusted", "persist-credentials" => false }
    problems << "the trusted checkout inputs are not exactly #{want.inspect}: #{trusted["with"].inspect}" unless trusted["with"] == want
  end
  pr = checkouts.find { |s| (s["with"] || {})["path"] == "pr" }
  if pr.nil?
    problems << "no checkout has path: pr"
  else
    want = { "path" => "pr", "ref" => "${{ github.event.pull_request.head.sha }}", "fetch-depth" => 0, "persist-credentials" => false }
    problems << "the pr checkout inputs are not exactly #{want.inspect}: #{pr["with"].inspect}" unless pr["with"] == want
  end

  tokens = steps.select { |s| s["uses"].to_s.start_with?("actions/create-github-app-token@") }
  problems << "there is not exactly one App token step: #{tokens.length}" unless tokens.length == 1
  commit_if = "steps.prepare.outputs.commit == #{q}true#{q}"
  tokens.each do |s|
    w = s["with"] || {}
    problems << "the App token step id is not token: #{s["id"]}" unless s["id"] == "token"
    problems << "the App token step if is not exactly #{commit_if}: #{s["if"]}" unless s["if"].to_s.strip == commit_if
    want = {
      "client-id" => "${{ secrets.SDK_CORE_TRIGGER_APP_CLIENT_ID }}",
      "private-key" => "${{ secrets.SDK_CORE_TRIGGER_APP_KEY }}",
      "repositories" => "${{ github.event.repository.name }}",
      "permission-contents" => "write",
    }
    problems << "the App token inputs are not exactly #{want.inspect}: #{w.inspect}" unless w == want
    perms = w.select { |k, _| k.start_with?("permission-") }
    problems << "the App token permissions are not exactly {\"permission-contents\"=>\"write\"}: #{perms.inspect}" unless perms == { "permission-contents" => "write" }
    problems << "the App token repositories is not this repository: #{w["repositories"]}" unless w["repositories"] == "${{ github.event.repository.name }}"
    problems << "the App token client-id is not SDK_CORE_TRIGGER_APP_CLIENT_ID: #{w["client-id"]}" unless w["client-id"] == "${{ secrets.SDK_CORE_TRIGGER_APP_CLIENT_ID }}"
    problems << "the App token private-key is not SDK_CORE_TRIGGER_APP_KEY: #{w["private-key"]}" unless w["private-key"] == "${{ secrets.SDK_CORE_TRIGGER_APP_KEY }}"
  end

  kind = lambda do |s|
    if s["uses"].to_s.start_with?("actions/checkout@") then "checkout"
    elsif s["id"] == "prepare" then "prepare"
    elsif s["id"] == "token" then "token"
    elsif s["id"] == "push" then "push"
    elsif s["run"].to_s.include?("core-trigger-comment.sh") then "comment"
    else "other: #{label.(s)}"
    end
  end
  order = steps.map(&kind)
  want_order = %w[checkout checkout prepare token push comment]
  problems << "the steps are not in the order #{want_order.join(", ")}: #{order.join(", ")}" unless order == want_order

  # Nothing that reads PR data holds the App token
  steps.each do |s|
    next if s["id"] == "push"
    problems << "a step other than push uses the App token: #{label.(s)}" if s.to_s.include?("steps.token.outputs.token")
  end
  token_at = steps.index { |s| s["id"] == "token" } || steps.length
  steps[0...token_at].each do |s|
    ((s["env"] || {}).merge(s["with"] || {})).each do |k, v|
      problems << "#{label.(s)} before the App token step reads a token or secret in #{k}" if v.to_s =~ /token/i || v.to_s.include?("secrets.")
    end
  end
  push = steps.find { |s| s["id"] == "push" }
  if push.nil?
    problems << "no step has id: push"
  else
    problems << "the push step if is not exactly #{commit_if}: #{push["if"]}" unless push["if"].to_s.strip == commit_if
    want = {
      "APP_TOKEN" => "${{ steps.token.outputs.token }}",
      "HEAD_SHA" => "${{ github.event.pull_request.head.sha }}",
      "BRANCH" => "${{ github.event.pull_request.head.ref }}",
    }
    problems << "the push env is not exactly #{want.inspect}: #{push["env"].inspect}" unless push["env"] == want
  end

  prepare = steps.find { |s| s["id"] == "prepare" }
  if prepare.nil?
    problems << "no step has id: prepare"
  else
    penv = prepare["env"] || {}
    want_keys = %w[BASE_SHA HEAD_SHA TITLE GIT_AUTHOR_NAME GIT_AUTHOR_EMAIL GIT_COMMITTER_NAME GIT_COMMITTER_EMAIL]
    problems << "the prepare env keys are not exactly #{want_keys.join(", ")}: #{penv.keys.inspect}" unless penv.keys.sort == want_keys.sort
    {
      "BASE_SHA" => "${{ github.sha }}",
      "HEAD_SHA" => "${{ github.event.pull_request.head.sha }}",
      "TITLE" => "${{ github.event.pull_request.title }}",
    }.each { |k, v| problems << "prepare #{k} is not #{v}: #{penv[k]}" unless penv[k] == v }
    %w[GIT_AUTHOR_NAME GIT_COMMITTER_NAME].each do |k|
      problems << "prepare #{k} is not coproduct-sdk-core-trigger[bot]: #{penv[k]}" unless penv[k] == "coproduct-sdk-core-trigger[bot]"
    end
    %w[GIT_AUTHOR_EMAIL GIT_COMMITTER_EMAIL].each do |k|
      problems << "prepare #{k} is not the bot noreply address: #{penv[k]}" unless penv[k].to_s =~ /\A\d+\+coproduct-sdk-core-trigger\[bot\]@users\.noreply\.github\.com\z/
    end
  end

  pins = [
    "actions/checkout@3d3c42e5aac5ba805825da76410c181273ba90b1 # v7.0.1",
    "actions/create-github-app-token@64ab729a6294000f5aa4a4bc0b73d1f32bc45510 # v3.3.0",
  ]
  uses_lines = raw.lines.map(&:strip).select { |l| l =~ /\A(- )?uses:/ }.map { |l| l.sub(/\A(- )?uses:\s*/, "") }
  uses_lines.each { |u| problems << "uses is not one of the pinned actions: #{u}" unless pins.include?(u) }
  problems << "the uses lines do not match the parsed steps" unless uses_lines.length == steps.count { |s| s.key?("uses") }

  # Every script is the trusted checkout, run under bash from the job root.
  # Each run line is exact, so nothing can run from the PR checkout beside it
  want_runs = {
    "prepare" => "trusted/scripts/release/core-trigger.sh prepare pr \"$BASE_SHA\" \"$HEAD_SHA\" \"$TITLE\"",
    "push" => "trusted/scripts/release/core-trigger.sh push pr \"$HEAD_SHA\" \"$BRANCH\"",
    "comment" => "trusted/scripts/release/core-trigger-comment.sh \"$GITHUB_REPOSITORY\" \"$PR_NUMBER\"",
  }
  run_steps = steps.select { |s| s.key?("run") }
  problems << "the run steps are not exactly prepare, push, and comment: #{run_steps.map(&kind).inspect}" unless run_steps.map(&kind) == %w[prepare push comment]
  run_steps.each do |s|
    want = want_runs[kind.(s)]
    problems << "the #{kind.(s)} run is not exactly #{want}: #{s["run"].to_s.strip}" unless want && s["run"].to_s.strip == want
  end
  problems << "the job sets defaults" if job.key?("defaults") || wf.key?("defaults")
  steps.each do |s|
    problems << "#{label.(s)} sets working-directory" if s.key?("working-directory")
    next unless s.key?("run")
    run = s["run"].to_s
    problems << "a run script contains ${{ }}: #{label.(s)}" if run.include?("${{")
    problems << "#{label.(s)} has no shell: bash" unless s["shell"] == "bash"
    problems << "#{label.(s)} does not run a script from trusted/scripts/release/" unless run.include?("trusted/scripts/release/")
  end

  comment = steps.find { |s| s["run"].to_s.include?("core-trigger-comment.sh") }
  if comment.nil?
    problems << "no step runs core-trigger-comment.sh"
  else
    want = "steps.push.outputs.pushed == #{q}true#{q}"
    problems << "the comment step if is not exactly #{want}: #{comment["if"]}" unless comment["if"].to_s.strip == want
    want = { "GH_TOKEN" => "${{ github.token }}", "PR_NUMBER" => "${{ github.event.pull_request.number }}" }
    problems << "the comment env is not exactly #{want.inspect}: #{comment["env"].inspect}" unless comment["env"] == want
  end
  puts problems
' "$cf" 2>&1); then
  echo "FAIL $cf: could not parse: $ctout"; fails=$((fails + 1))
elif [ -z "$ctout" ]; then
  echo "ok   $cf: runs no PR code, scopes the App token to the push, and comments only after a push"
else
  while IFS= read -r line; do echo "FAIL $cf: $line"; done <<< "$ctout"
  fails=$((fails + 1))
fi

# An edit runs only the title checks. GitHub counts a skipped job or step as
# passed, so both checks run on every event with no condition anywhere
pt=.github/workflows/pr-title.yml
if [ ! -f "$pt" ]; then
  echo "FAIL $pt: does not exist"; fails=$((fails + 1))
elif ! ptout=$(ruby -ryaml -e '
  wf = YAML.load_file(ARGV[0])
  problems = []
  # Psych reads a bare on: key as true
  want_keys = [true, "jobs", "name", "permissions"]
  problems << "the workflow keys are not exactly name, on, permissions, and jobs: #{wf.keys.inspect}" unless wf.keys.sort_by(&:to_s) == want_keys.sort_by(&:to_s)
  want_on = { "pull_request" => { "types" => %w[opened synchronize reopened edited] } }
  problems << "on is not exactly #{want_on.inspect}: #{wf[true].inspect}" unless wf[true] == want_on
  problems << "name is not PR title checks: #{wf["name"].inspect}" unless wf["name"] == "PR title checks"
  problems << "permissions are not exactly contents: read: #{wf["permissions"].inspect}" unless wf["permissions"] == { "contents" => "read" }
  jobs = wf["jobs"] || {}
  problems << "the jobs are not exactly core and title: #{jobs.keys.sort.inspect}" unless jobs.keys.sort == %w[core title]
  problems << "the title job is not named PR title" unless (jobs["title"] || {})["name"] == "PR title"
  problems << "the core job is not named Shared core release" unless (jobs["core"] || {})["name"] == "Shared core release"
  # Exact keys at every level rule out an if, needs, continue-on-error, a
  # timeout, a shell or working-directory override, extra env, and an extra
  # step that could rewrite the script before it runs
  jobs.each do |name, job|
    problems << "#{name} keys are not exactly name, runs-on, and steps: #{job.keys.inspect}" unless job.keys.sort == %w[name runs-on steps]
    steps = job["steps"] || []
    unless steps.length == 2
      problems << "#{name} does not have exactly a checkout step and a check step: #{steps.length} steps"
      next
    end
    checkout, check = steps
    problems << "the #{name} checkout step keys are not uses and an optional with: #{checkout.keys.inspect}" unless (checkout.keys - %w[with]) == ["uses"]
    problems << "#{name} checks out with an action other than actions/checkout pinned to a full SHA: #{checkout["uses"]}" unless checkout["uses"].to_s =~ %r{\Aactions/checkout@[0-9a-f]{40}\z}
    problems << "the #{name} check step keys are not exactly env and run: #{check.keys.inspect}" unless check.keys.sort == %w[env run]
    problems << "the #{name} check step env is not exactly TITLE: #{(check["env"] || {}).keys.inspect}" unless (check["env"] || {}).keys == ["TITLE"]
    problems << "a #{name} run script contains ${{ }}: #{check["run"].to_s.lines.first}" if check["run"].to_s.include?("${{")
  end
  # The title reaches the scripts only through env, because a fork can set it.
  # Each run script must match exactly, so a suffix like || true cannot turn
  # a failing check green
  title_env = "${{ github.event.pull_request.title }}"
  want_runs = {
    "title" => %q{scripts/release/ci-report.sh "PR title" -- scripts/release/pr-title.sh "$TITLE"},
    "core" => %Q{base=$(scripts/release/pr-base.sh)\nscripts/release/ci-report.sh "Shared core release" -- scripts/release/core-changed.sh --check "$base" "$TITLE"},
  }
  want_runs.each do |name, cmd|
    found = ((jobs[name] || {})["steps"] || []).any? { |s| (s["env"] || {})["TITLE"] == title_env && s["run"].to_s.strip == cmd }
    problems << "no #{name} step runs exactly #{cmd.lines.last.strip} with TITLE from the PR title" unless found
  end
  puts problems
' "$pt" 2>&1); then
  echo "FAIL $pt: could not parse: $ptout"; fails=$((fails + 1))
elif [ -z "$ptout" ]; then
  echo "ok   $pt: edits run only the title checks, which never skip"
else
  while IFS= read -r line; do echo "FAIL $pt: $line"; done <<< "$ptout"
  fails=$((fails + 1))
fi

# A release failure alerts only while this shape holds: the watcher hears every
# release workflow, a failed alert job still reaches Slack, run data never
# reaches a shell as text, and the names it reads from a run still exist
ra=.github/workflows/release-alerts.yml
if [ ! -f "$ra" ]; then
  echo "FAIL $ra: does not exist"; fails=$((fails + 1))
elif ! raout=$(ruby -ryaml -e '
  wf = YAML.load_file(ARGV[0])
  q = "\x27"
  problems = []
  watched = ["Publish React Native", "Publish Flutter", "Publish iOS", "Release Please"]
  # Psych reads a bare on: key as true
  on = wf["on"] || wf[true] || {}
  problems << "on is not exactly workflow_run and workflow_dispatch: #{on.keys.inspect}" unless on.keys.sort == %w[workflow_dispatch workflow_run]
  want_run = { "workflows" => watched, "types" => ["completed"] }
  problems << "workflow_run is not exactly #{want_run.inspect}: #{on["workflow_run"].inspect}" unless on["workflow_run"] == want_run
  dispatch = on["workflow_dispatch"] || {}
  inputs = dispatch["inputs"] || {}
  problems << "workflow_dispatch inputs are not exactly test_run_id and test_attempt: #{inputs.keys.inspect}" unless dispatch.keys == ["inputs"] && inputs.keys.sort == %w[test_attempt test_run_id]
  want_perms = { "issues" => "write", "actions" => "read" }
  problems << "top-level permissions are not exactly #{want_perms.inspect}: #{wf["permissions"].inspect}" unless wf["permissions"] == want_perms
  jobs = wf["jobs"] || {}
  want_if = "always() && (needs.alert.result != #{q}success#{q} || needs.alert.outputs.slack_payload != #{q}#{q})"
  problems << "the slack job if is not exactly #{want_if}: #{(jobs["slack"] || {})["if"]}" unless (jobs["slack"] || {})["if"] == want_if
  want_env = { "name" => "sdk-release-alerts", "deployment" => false }
  problems << "the slack job environment is not exactly #{want_env.inspect}: #{(jobs["slack"] || {})["environment"].inspect}" unless (jobs["slack"] || {})["environment"] == want_env
  problems << "the slack job does not need exactly alert: #{(jobs["slack"] || {})["needs"].inspect}" unless Array((jobs["slack"] || {})["needs"]) == ["alert"]
  jobs.each do |name, job|
    problems << "the #{name} job sets permissions" if job.key?("permissions")
    problems << "the #{name} job calls a reusable workflow" if job.key?("uses")
    problems << "the #{name} job has an environment, which only slack may" if name != "slack" && job.key?("environment")
    (job["steps"] || []).each do |step|
      label = step["name"] || step["id"] || step["uses"]
      problems << "#{name} step #{label} uses an action: #{step["uses"]}" if step.key?("uses")
      problems << "#{name} step #{label} has ${{ in its run script" if step["run"].to_s.include?("${{")
    end
  end
  # The only expression over secrets is the webhook in the posting step, so no
  # other secret can reach the post
  steps = (jobs["slack"] || {})["steps"] || []
  at = steps.index { |s| s["name"] == "Post to Slack" }
  hook = at && (steps[at]["env"] || {})["WEBHOOK"]
  want_hook = "${{ secrets.SLACK_SDK_RELEASE_ALERTS_WEBHOOK }}"
  problems << "the Post to Slack WEBHOOK is not exactly #{want_hook}: #{hook.inspect}" unless hook == want_hook
  reads = []
  walk = lambda do |node, path|
    case node
    when Hash then node.each { |k, v| walk.(v, path + [k]) }
    when Array then node.each_with_index { |v, i| walk.(v, path + [i]) }
    else reads << path.join(".") if node.to_s =~ /SLACK_SDK_RELEASE_ALERTS_WEBHOOK|\$\{\{.*\bsecrets\b/m
    end
  end
  walk.(wf, [])
  outside = reads - ["jobs.slack.steps.#{at}.env.WEBHOOK"]
  problems << "a secret is read outside the Post to Slack WEBHOOK: #{outside.join(", ")}" unless outside.empty?
  names = ARGV[1..].map { |f| YAML.load_file(f)["name"] }
  problems << "the watched names #{watched.inspect} are not the workflow names #{names.inspect}" unless watched == names
  # The alert job reads these names from a run to tell what happened
  ARGV[1..3].each do |f|
    file = File.basename(f)
    theirs = YAML.load_file(f)["jobs"].values
    ["Release the docs", "Result"].each do |want|
      problems << "#{file} has no job named #{want}" unless theirs.any? { |j| j["name"] == want }
    end
    mode = theirs.find { |j| j["name"] == "Decide the run mode" }
    if mode.nil?
      problems << "#{file} has no job named Decide the run mode"
    elsif (mode["steps"] || []).none? { |s| s["name"] == "Say this run only checks" }
      problems << "#{file} has no step named Say this run only checks in Decide the run mode"
    end
  end
  puts problems
' "$ra" .github/workflows/publish.yml .github/workflows/publish-flutter.yml .github/workflows/publish-ios.yml .github/workflows/release-please.yml 2>&1); then
  echo "FAIL $ra: could not parse: $raout"; fails=$((fails + 1))
elif [ -z "$raout" ]; then
  echo "ok   $ra: hears every release, reaches Slack when the alert job fails, and reads names that exist"
else
  while IFS= read -r line; do echo "FAIL $ra: $line"; done <<< "$raout"
  fails=$((fails + 1))
fi

# github.triggering_actor changes when someone re-runs a job, so the release
# decision reads github.actor_id, which stays the original dispatcher
for f in .github/workflows/*.yml; do
  if grep -n -F 'triggering_actor' "$f"; then
    echo "FAIL $f: uses github.triggering_actor"; fails=$((fails + 1))
  else
    echo "ok   $f: never reads github.triggering_actor"
  fi
done

[ "$fails" -eq 0 ] && echo "all passed" || { echo "$fails failed"; exit 1; }
