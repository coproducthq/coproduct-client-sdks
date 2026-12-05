# Release scripts

Shared release checks live directly in `scripts/release/`. The Flutter SDK's
own pipeline lives in `flutter/`. `RELEASING.md` at the repository root is the
contributor guide.

| Path | What it is |
|---|---|
| `check-all.sh` | Optional local run of the PR checks that apply to this branch |
| `pr-title.sh` | Checks a PR title against Conventional Commits |
| `identity/check.sh` | Checks that every version line release-please manages equals the manifest, and that only release PRs move it |
| `core-changed.sh` | Writes `CORE_RELEASE_TRIGGER` into the SDKs a shared core change affects, and checks it on PRs |
| `core-trigger.sh` | Decides, commits, and pushes missing core release triggers on a PR branch from this repository, for the Core release trigger workflow |
| `core-trigger-comment.sh` | Posts that workflow's one-time comment asking the author to pull |
| `release-config-check.sh` | Dry-runs release-please against a pushed branch and checks what a release PR would update |
| `ci-report.sh`, `checks-result.sh` | Job summaries for the PR checks, and the "All checks passed" decision |
| `flutter/` | The Flutter SDK's release pipeline |
| `assert-safe-path.sh` | Shared guard: accepts only a path that does not exist, or one it already marked. Staging deletes and rewrites the directory it is given, so this is what stops it destroying a directory it does not own |

Each script with a `.test.sh` or `.test.mjs` file beside it is tested by
running that file.

## The Flutter pipeline

Full runbook, prerequisites, and the publish procedure: the **Flutter** section
of [`DEVELOPMENT.md`](../../DEVELOPMENT.md). This file maps the pipeline to the
files that implement it.

Start with `flutter/preflight.sh`, which checks every pinned toolchain in a
second rather than letting a missing one surface part-way through a half-hour
run. Then run everything through `flutter/measure.sh`, which wraps
`flutter/release.sh` and runs the stages in order, stopping at the first
failure.

`preflight.sh` restates the pinned versions rather than sourcing them, because
the scripts that own them run work as a side effect and cannot be sourced.
`preflight.test.sh` asserts the two agree, so they cannot drift apart in
silence.

```
flutter/
├── preflight.sh      checks every pinned toolchain before anything is built
├── release.sh        orchestrator: runs every stage in order
├── measure.sh        wraps release.sh and reports the archive sizes
├── publish.sh        the only supported way to publish
├── verify-seal.sh    re-seals the stage and diffs it against the pipeline's seal
├── stages/           the steps that produce the package
├── gates/            the checks that decide whether it may ship
├── ci/               toolchain setup and the package handoff for the CI jobs
├── bin/  lib/  test/ Dart tooling for the checks that need real parsing
├── assets/           canonical license texts the audit compares against
└── license-policy.json
```

### Stages — produce the package

| Script | Does |
|---|---|
| `stages/build-binaries.sh` | Builds the six shipped architectures from a clean `CARGO_TARGET_DIR`, verifies symbols and the iOS deployment target, and writes `BUILD-STAMP.json` (commit + per-file SHA-256) |
| `stages/stage-package.sh` | Copies tracked files plus the built binaries into the staging directory. Refuses a dirty tree, and refuses binaries whose stamp names a commit other than `HEAD` |
| `stages/seal-package.sh` | Prints one line per publishable file: sha256, size, mode, path. The file list comes from pub's own selection, not a directory walk |
| `stages/extract-archive.sh` | Extracts what pub would actually upload |
| `stages/consumer-from-archive.sh` | Builds a disposable consumer app against the extracted archive, so later gates test the shipped artifact rather than the source tree |

### Gates — decide whether it may ship

| Script | Checks |
|---|---|
| `bin/check_identity.dart` | The pubspec, SDK constant, README and podspec all name the same version, *and* that version is a publishable release semver rather than a dev value |
| `bin/license_audit.dart` | Third-party notices match a fresh audit of the shipped dependency graph, and nothing copyleft ships |
| `bin/check_archive.dart` | Archive membership both ways, size limits, exact file count, and every staged binary re-verified against the build stamp |
| `gates/gate-suite.sh` | Both platforms on both Flutter toolchains, symbols in the shipped artifacts, the privacy manifest in the release iOS app, both native unit suites, device acceptance, the testing library, and both no-Rust gates |
| `gates/privacy-manifest-check.sh` | The release iOS app built from the package carries exactly one Coproduct privacy manifest, declaring `UserDefaults` with reason `CA92.1`. It checks the manifest Xcode's privacy report reads, not the report itself, which Xcode generates only from an archive in the Organizer |
| `gates/no-rust-gate.sh` | The package builds with no Rust toolchain reachable — the SDK's whole reason for shipping prebuilt binaries |
| `gates/mutation-gates.sh` | That the release gates it enumerates fail, and name the mutation, when their input is broken. The privacy-manifest check is not yet among them |

### CI — set up the runner and hand the package on

| Script | Does |
|---|---|
| `ci/setup-toolchains.sh` | Installs FVM, both Flutter toolchains, Rust from `rust-toolchain.toml`, `cargo-ndk`, the codegen, `cargo-expand` and the NDK, selects Xcode, then runs `preflight.sh`. `--publish` installs only the primary Flutter |
| `ci/handoff.sh` | Packs the stage, seal and build stamp into one tar and prints its SHA-256, and unpacks it only after checking that hash and refusing any entry that is not a plain file or directory |

`publish.sh` refuses a stage inside a git repository, so a handoff unpacked
into a checkout cannot be published.

### Why mutation gates exist

A gate that passes on a broken subject is worse than no gate: it reports
confidence it has not earned. `gates/mutation-gates.sh` breaks the package in a
series of specific ways and requires each gate to fail *and name the mutation*,
with a green baseline established first so that a gate already red for an
unrelated reason cannot masquerade as a catch.

The privacy-manifest check has so far been shown to fail only by hand. It has no
standing mutation yet.

Every defect found in this pipeline so far was a gate verifying an adjacent
property rather than the one that mattered — the file exists, the symbols
resolve, the hash is self-consistent. A real arm64 library placed in
`armeabi-v7a/` passed everything, because nothing checked that a binary matched
the architecture its own path claimed.

**When you add a gate, add its mutation.** The question to answer is not "does
this pass on a good package" but "what would still get through".

## The iOS pipeline

Full runbook, the mirror checklist, and the bad-version procedure: the **iOS**
section of [`DEVELOPMENT.md`](../../DEVELOPMENT.md). This file maps the pipeline
to the files that implement it. Everything lives in `ios/`, and the xcframework
is built by `scripts/package/ios-release-xcframework.sh`.

| File | Role |
|---|---|
| `ios/release.sh` | Orchestrator: builds, audits licenses, stages, and gates one release. PR checks and the publish workflow both run it |
| `ios/stage-mirror.sh` | Stages the mirror tree, the release asset, its checksum, and a local copy the gates build against |
| `ios/manifest.mjs` | Writes and checks the generated `Package.swift` |
| `ios/gates.sh` | Builds and launches the consumer apps on the staged package and checks the device archives |
| `ios/boot-sim.sh`, `ios/launch.sh` | Boot a simulator and launch an app against a local fixture server |
| `ios/handoff.sh` | Packs the stage into one tar for the publish job and unpacks it against a SHA-256 |
| `ios/publish-mirror.sh` | Publishes the stage to the mirror. Exits 0 published or already published, 3 mismatch, 4 version is not the tag, 5 immutable releases off, anything else retryable |
| `ios/confirm.sh` | Has a fresh app install the published release from the mirror and reach a ready SDK |
| `ios/release-mode.mjs`, `ios/finalize.mjs` | Decide whether a run may release, and whether a failed publish marks the draft release |
| `ios/privacy-check.sh` | Holds the privacy manifests to the facts they declare |
| `sdk-isolation-check.sh` | Proves an iOS change leaves the React Native and Flutter release setup alone |

The workflow is `.github/workflows/publish-ios.yml`. The `ios` and
`ios-release-archive` jobs in `pr-checks.yml` run the script tests and the same
`release.sh` on pull requests.

## Related scripts outside this directory

The pipeline calls into these; they are not Flutter-release-only.

| Path | Role |
|---|---|
| `scripts/audit/frb-symbol-check.sh` | Verifies required symbols are defined, and that each library matches the architecture its path claims |
| `scripts/package/flutter-build-native.sh` | Maintainer debug build. Never a release input — the pipeline builds its own from a clean commit |
| `scripts/build/artifact-linked-flutter-*.sh` | Consumer-test and acceptance builds the gate suite runs |
| `scripts/build/with-fvm-toolchain.sh` | Pins an exact Flutter/Dart onto `PATH` for a command |
