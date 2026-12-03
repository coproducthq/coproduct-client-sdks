import 'shipped_graph.dart';

/// Thrown for an unknown flag, a flag with no value, or a path that does not
/// resolve from the repo root. The CLI exits 2 on it, before touching cargo
class LicenseAuditUsageError implements Exception {
  LicenseAuditUsageError(this.message);
  final String message;
  @override
  String toString() => 'LicenseAuditUsageError: $message';
}

/// The resolved inputs for one license audit run. Every path is absolute
class LicenseAuditOptions {
  const LicenseAuditOptions({
    required this.manifestPath,
    required this.packageDir,
    required this.policyPath,
    required this.vendoredDir,
    required this.targets,
    required this.write,
  });
  final String manifestPath;
  final String packageDir;
  final String policyPath;

  /// Upstream notices for crates that package no license file. They live
  /// beside the policy that marks those crates vendored, so each package's
  /// policy and texts travel together
  final String vendoredDir;
  final List<String> targets;
  final bool write;
}

const licenseAuditUsage = 'usage: dart run bin/license_audit.dart [--write] '
    '[--manifest-path <path>] [--package-dir <path>] [--policy <path>] '
    '[--targets <triple,triple,...>]\n'
    'paths are relative to the repo root';

/// Parses the license audit's arguments. With no flags the result is the
/// Flutter package's crate, package dir, policy, and six shipped targets, so
/// the Flutter invocation never changes. Every path flag is relative to
/// [repoRoot], the one base, because a mis-resolved package dir under
/// --write would overwrite another package's notices
LicenseAuditOptions parseLicenseAuditArgs(List<String> args, {required String repoRoot}) {
  var manifest = 'ffi/coproduct-ffi-frb/Cargo.toml';
  var packageDir = 'sdks/flutter/coproduct';
  var policy = 'scripts/release/flutter/license-policy.json';
  List<String> targets = shippedTargets;
  var write = false;

  String valueFor(String flag, int index) {
    if (index + 1 >= args.length || args[index + 1].startsWith('--')) {
      throw LicenseAuditUsageError('$flag needs a value');
    }
    return args[index + 1];
  }

  String relativePath(String flag, String value) {
    if (value.isEmpty || value.startsWith('/')) {
      throw LicenseAuditUsageError('$flag takes a path relative to the repo root, got "$value"');
    }
    return value;
  }

  for (var i = 0; i < args.length; i++) {
    final arg = args[i];
    switch (arg) {
      case '--write':
        write = true;
      case '--manifest-path':
        manifest = relativePath(arg, valueFor(arg, i++));
      case '--package-dir':
        packageDir = relativePath(arg, valueFor(arg, i++));
      case '--policy':
        policy = relativePath(arg, valueFor(arg, i++));
      case '--targets':
        final parsed = valueFor(arg, i++).split(',').map((t) => t.trim()).toList();
        if (parsed.any((t) => t.isEmpty)) {
          throw LicenseAuditUsageError('--targets has an empty entry');
        }
        targets = parsed;
      default:
        throw LicenseAuditUsageError('unknown argument "$arg"');
    }
  }

  return LicenseAuditOptions(
    manifestPath: '$repoRoot/$manifest',
    packageDir: '$repoRoot/$packageDir',
    policyPath: '$repoRoot/$policy',
    vendoredDir: '$repoRoot/${_parentOf(policy)}assets/vendored',
    targets: targets,
    write: write,
  );
}

/// The directory part of a repo-relative path, with its trailing slash, or
/// empty for a file at the repo root
String _parentOf(String path) {
  final slash = path.lastIndexOf('/');
  return slash < 0 ? '' : path.substring(0, slash + 1);
}
