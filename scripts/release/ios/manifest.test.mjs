import { test } from 'node:test';
import assert from 'node:assert/strict';
import { createHash } from 'node:crypto';
import { mkdtempSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { checkShipped, diffOutsideBinary, releaseUrl, renderManifest } from './manifest.mjs';

const VERSION = '1.2.3';
const ASSET = 'coproduct_ffi_uniffiFFI.xcframework.zip';
const CHECKSUM = 'a'.repeat(64);
const urlManifest = () => renderManifest({ binary: { url: releaseUrl(VERSION), checksum: CHECKSUM } });
const pathManifest = () => renderManifest({ binary: { path: 'coproduct_ffi_uniffiFFI.xcframework' } });
const productsBlock = (text) => text.slice(text.indexOf('\n    products: ['), text.indexOf('\n    targets: ['));

test('url manifest declares tools 6.0', () => {
  for (const text of [urlManifest(), pathManifest()]) {
    assert.equal(text.split('\n')[0], '// swift-tools-version: 6.0');
  }
  assert.deepEqual(checkShipped(urlManifest(), { version: VERSION, checksum: CHECKSUM, asset: ASSET }), []);
  const newer = urlManifest().replace('swift-tools-version: 6.0', 'swift-tools-version: 6.3');
  const problems = checkShipped(newer, { version: VERSION, checksum: CHECKSUM, asset: ASSET });
  assert.ok(problems.some((p) => p.includes('6.0')), problems.join('\n'));
});

test('url manifest points at the mirror release asset', () => {
  assert.equal(
    releaseUrl(VERSION),
    'https://github.com/coproducthq/coproduct-ios-sdk/releases/download/1.2.3/coproduct_ffi_uniffiFFI.xcframework.zip'
  );
  const text = urlManifest();
  assert.ok(text.includes(`url: "${releaseUrl(VERSION)}"`), text);
  assert.ok(text.includes(`checksum: "${CHECKSUM}"`), text);
  assert.ok(!text.includes('path:'), text);
  assert.throws(() => releaseUrl('v1.2.3'));
  assert.throws(() => releaseUrl('ios-v1.2.3'));
});

test('path and url manifests differ only in the binary target', () => {
  const url = urlManifest();
  const path = pathManifest();
  assert.notEqual(url, path);
  assert.ok(path.includes('path: "coproduct_ffi_uniffiFFI.xcframework"'), path);
  assert.equal(diffOutsideBinary(url, path), true);
  assert.equal(diffOutsideBinary(url, path.replace('.iOS(.v15)', '.iOS(.v16)')), false);
  assert.equal(diffOutsideBinary(url, path.replace('swiftLanguageModes: [.v5]', 'swiftLanguageModes: [.v6]')), false);
  assert.equal(diffOutsideBinary(url, path.replace('name: "coproduct_ffi_uniffiFFI"', 'name: "Other"')), false);
});

test('check reports a checksum that does not match the zip', () => {
  const problems = checkShipped(urlManifest(), { version: VERSION, checksum: 'b'.repeat(64), asset: ASSET });
  assert.ok(problems.some((p) => p.includes('checksum')), problems.join('\n'));

  const dir = mkdtempSync(join(tmpdir(), 'manifest-test-'));
  try {
    const zip = join(dir, ASSET);
    writeFileSync(zip, 'zip bytes');
    const real = createHash('sha256').update('zip bytes').digest('hex');
    const shipped = renderManifest({ binary: { url: releaseUrl(VERSION), checksum: real } });
    assert.deepEqual(checkShipped(shipped, { version: VERSION, checksum: real, asset: ASSET }), []);
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
});

test('check reports a version segment that does not match', () => {
  const problems = checkShipped(urlManifest(), { version: '1.2.4', checksum: CHECKSUM, asset: ASSET });
  assert.ok(problems.some((p) => p.includes('1.2.4')), problems.join('\n'));
  const renamed = checkShipped(urlManifest(), { version: VERSION, checksum: CHECKSUM, asset: 'other.zip' });
  assert.ok(renamed.some((p) => p.includes('other.zip')), renamed.join('\n'));
  const local = checkShipped(pathManifest(), { version: VERSION, checksum: CHECKSUM, asset: ASSET });
  assert.ok(local.length > 0, 'a path-form manifest must never pass as the shipped one');
});

test('CoproductFFI is never a product', () => {
  for (const text of [urlManifest(), pathManifest()]) {
    const products = productsBlock(text);
    assert.ok(!products.includes('"CoproductFFI"'), products);
    assert.ok(products.includes('name: "Coproduct"'), products);
    assert.ok(products.includes('name: "CoproductLocation"'), products);
    assert.ok(!text.includes('testTarget'), text);
  }
  const leaked = urlManifest().replace('targets: ["CoproductLocation"]', 'targets: ["CoproductLocation", "CoproductFFI"]');
  const problems = checkShipped(leaked, { version: VERSION, checksum: CHECKSUM, asset: ASSET });
  assert.ok(problems.some((p) => p.includes('CoproductFFI')), problems.join('\n'));
});
