import { test } from 'node:test';
import assert from 'node:assert/strict';
import { execFileSync } from 'node:child_process';
import { mkdtempSync, readFileSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { dirname, join } from 'node:path';
import { fileURLToPath } from 'node:url';
import { toRemotePackage } from './remote-package.mjs';

const here = dirname(fileURLToPath(import.meta.url));
const CLI = join(here, 'remote-package.mjs');
const PBXPROJ = join(
  here,
  '..',
  '..',
  '..',
  'consumer-tests/ios/CoproductConsumerIOS/CoproductConsumerIOS.xcodeproj/project.pbxproj'
);
const original = readFileSync(PBXPROJ, 'utf8');
const REF = 'D8D56E9C2FCAA4110086EF9F';
const REMOTE_COMMENT = `${REF} /* XCRemoteSwiftPackageReference "coproduct-ios-sdk" */`;

test('replaces the local package with the mirror at the exact version', () => {
  const text = toRemotePackage(original, '1.2.3');
  assert.doesNotMatch(text, /XCLocalSwiftPackageReference/);
  assert.doesNotMatch(text, /build\/ios-spm/);
  assert.ok(
    text.includes(`/* Begin XCRemoteSwiftPackageReference section */
\t\t${REMOTE_COMMENT} = {
\t\t\tisa = XCRemoteSwiftPackageReference;
\t\t\trepositoryURL = "https://github.com/coproducthq/coproduct-ios-sdk";
\t\t\trequirement = {
\t\t\t\tkind = exactVersion;
\t\t\t\tversion = 1.2.3;
\t\t\t};
\t\t};
/* End XCRemoteSwiftPackageReference section */`),
    text
  );
});

test('points packageReferences at the remote reference', () => {
  const text = toRemotePackage(original, '1.2.3');
  assert.match(text, new RegExp(`packageReferences = \\(\\n\\t+${REMOTE_COMMENT.replace(/[*/()"]/g, '\\$&')},\\n\\t+\\);`));
});

test('gives the Coproduct product dependency its package line', () => {
  const text = toRemotePackage(original, '1.2.3');
  assert.ok(
    text.includes(`\t\tD8D56E9D2FCAA4110086EF9F /* Coproduct */ = {
\t\t\tisa = XCSwiftPackageProductDependency;
\t\t\tpackage = ${REMOTE_COMMENT};
\t\t\tproductName = Coproduct;
\t\t};`),
    text
  );
});

test('changes nothing outside the package reference and the product dependency', () => {
  const text = toRemotePackage(original, '1.2.3');
  const section = (kind) =>
    new RegExp(`/\\* Begin ${kind} section \\*/\\n[\\s\\S]*?/\\* End ${kind} section \\*/\\n`);
  const LOCAL_COMMENT = `${REF} /* XCLocalSwiftPackageReference "../../../build/ios-spm" */`;
  const rest = text
    .replace(section('XCRemoteSwiftPackageReference'), '')
    .replace(`\t\t\tpackage = ${REMOTE_COMMENT};\n`, '')
    .replaceAll(REMOTE_COMMENT, LOCAL_COMMENT);
  assert.equal(rest, original.replace(section('XCLocalSwiftPackageReference'), ''));
});

test('refuses a version that is not X.Y.Z', () => {
  for (const version of ['1.2', 'v1.2.3', '1.2.3-rc.1', '']) {
    assert.throws(() => toRemotePackage(original, version), /X\.Y\.Z/, version);
  }
});

test('refuses a project that has no local package reference', () => {
  const once = toRemotePackage(original, '1.2.3');
  assert.throws(() => toRemotePackage(once, '1.2.3'), /local package reference/);
});

test('refuses a project with two local package references', () => {
  const doubled = original.replace(
    '/* End XCLocalSwiftPackageReference section */',
    `\t\tAAAAAAAAAAAAAAAAAAAAAAAA /* XCLocalSwiftPackageReference "other" */ = {
\t\t\tisa = XCLocalSwiftPackageReference;
\t\t\trelativePath = other;
\t\t};
/* End XCLocalSwiftPackageReference section */`
  );
  assert.throws(() => toRemotePackage(doubled, '1.2.3'), /local package reference/);
});

test('refuses a product dependency that already names a package', () => {
  const named = original.replace(
    '\t\t\tisa = XCSwiftPackageProductDependency;\n',
    `\t\t\tisa = XCSwiftPackageProductDependency;\n\t\t\tpackage = ${REF} /* x */;\n`
  );
  assert.throws(() => toRemotePackage(named, '1.2.3'), /Coproduct product dependency/);
});

test('refuses a project whose Coproduct product dependency is missing', () => {
  const missing = original.replace('productName = Coproduct;', 'productName = Other;');
  assert.throws(() => toRemotePackage(missing, '1.2.3'), /Coproduct product dependency/);
});

test('CLI rewrites the file in place', () => {
  const file = join(mkdtempSync(join(tmpdir(), 'ios-remote-package-')), 'project.pbxproj');
  writeFileSync(file, original);
  execFileSync('node', [CLI, file, '2.0.0'], { encoding: 'utf8' });
  assert.equal(readFileSync(file, 'utf8'), toRemotePackage(original, '2.0.0'));
});

test('CLI exits non-zero and leaves the file alone on a refusal', () => {
  const file = join(mkdtempSync(join(tmpdir(), 'ios-remote-package-')), 'project.pbxproj');
  writeFileSync(file, original);
  assert.throws(() => execFileSync('node', [CLI, file, 'v2'], { stdio: 'pipe' }));
  assert.equal(readFileSync(file, 'utf8'), original);
});
