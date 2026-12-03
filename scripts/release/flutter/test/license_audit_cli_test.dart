import 'dart:io';

import 'package:coproduct_release/license_audit_args.dart';
import 'package:coproduct_release/shipped_graph.dart';
import 'package:test/test.dart';

void main() {
  // Tests run from scripts/release/flutter, three levels below the repo root
  final repoRoot = Directory.current.parent.parent.parent.path;

  test("license audit with no flags keeps Flutter's paths and targets", () {
    final options = parseLicenseAuditArgs(const [], repoRoot: repoRoot);
    expect(options.manifestPath, '$repoRoot/ffi/coproduct-ffi-frb/Cargo.toml');
    expect(options.packageDir, '$repoRoot/sdks/flutter/coproduct');
    expect(options.policyPath, '$repoRoot/scripts/release/flutter/license-policy.json');
    expect(options.vendoredDir, '$repoRoot/scripts/release/flutter/assets/vendored');
    expect(options.targets, const [
      'aarch64-apple-ios',
      'aarch64-apple-ios-sim',
      'x86_64-apple-ios',
      'armv7-linux-androideabi',
      'aarch64-linux-android',
      'x86_64-linux-android',
    ]);
    expect(options.targets, shippedTargets);
    expect(options.write, isFalse);
  });

  test('license audit resolves every path flag from the repo root', () {
    final options = parseLicenseAuditArgs(const [
      '--manifest-path',
      'ffi/coproduct-ffi-uniffi/Cargo.toml',
      '--package-dir',
      'sdks/ios',
      '--policy',
      'scripts/release/ios/license-policy.json',
      '--targets',
      'aarch64-apple-ios,aarch64-apple-ios-sim,x86_64-apple-ios',
      '--write',
    ], repoRoot: repoRoot);
    expect(options.manifestPath, '$repoRoot/ffi/coproduct-ffi-uniffi/Cargo.toml');
    expect(options.packageDir, '$repoRoot/sdks/ios');
    expect(options.policyPath, '$repoRoot/scripts/release/ios/license-policy.json');
    expect(options.vendoredDir, '$repoRoot/scripts/release/ios/assets/vendored');
    expect(options.targets, ['aarch64-apple-ios', 'aarch64-apple-ios-sim', 'x86_64-apple-ios']);
    expect(options.write, isTrue);
  });

  test('license audit rejects a flag with no value', () {
    expect(() => parseLicenseAuditArgs(const ['--package-dir'], repoRoot: repoRoot),
        throwsA(isA<LicenseAuditUsageError>()));
  });

  test('license audit rejects an absolute path flag', () {
    expect(
        () => parseLicenseAuditArgs(const ['--package-dir', '/tmp/elsewhere'], repoRoot: repoRoot),
        throwsA(isA<LicenseAuditUsageError>()));
  });

  test('license audit rejects an unknown flag', () {
    // Parsing happens before the cargo check, so this needs no toolchain
    final result = Process.runSync(
      Platform.resolvedExecutable,
      ['run', 'bin/license_audit.dart', '--manifest-pth', 'ffi/coproduct-ffi-uniffi/Cargo.toml'],
    );
    expect(result.exitCode, 2, reason: '${result.stdout}${result.stderr}');
    expect(result.stderr, contains('--manifest-pth'));
  });
}
