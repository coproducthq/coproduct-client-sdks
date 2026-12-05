import { test } from 'node:test';
import assert from 'node:assert/strict';
import { createHash } from 'node:crypto';
import { mkdtempSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { dirname, join } from 'node:path';
import { fileURLToPath } from 'node:url';
import { checkShipped, diffOutsideBinary, releaseUrl, renderManifest } from './manifest.mjs';

const DEV_MANIFEST = join(dirname(fileURLToPath(import.meta.url)), '../../../sdks/ios/Package.swift');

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

// --- drift against the dev manifest ------------------------------------------
// The generator restates sdks/ios/Package.swift by hand, so everything a
// consumer gets from it is compared here. Only the test targets, comments, and
// where the binary target comes from may differ

// Drops // comments outside string literals, so a url survives
function stripComments(text) {
  let out = '';
  for (let i = 0; i < text.length; i++) {
    if (text[i] === '"') {
      const end = text.indexOf('"', i + 1);
      out += text.slice(i, end + 1);
      i = end;
    } else if (text.startsWith('//', i)) {
      while (i < text.length && text[i] !== '\n') i++;
      out += '\n';
    } else {
      out += text[i];
    }
  }
  return out;
}

// Splits a Swift argument or array list at its top-level commas
function splitTopLevel(body) {
  const parts = [];
  let depth = 0;
  let current = '';
  for (let i = 0; i < body.length; i++) {
    const c = body[i];
    if (c === '"') {
      const end = body.indexOf('"', i + 1);
      current += body.slice(i, end + 1);
      i = end;
      continue;
    }
    if ('([{'.includes(c)) depth++;
    if (')]}'.includes(c)) depth--;
    if (c === ',' && depth === 0) {
      parts.push(current);
      current = '';
    } else {
      current += c;
    }
  }
  parts.push(current);
  // Whitespace and trailing commas are layout, not meaning
  return parts.map((p) => p.replace(/\s+/g, '').replace(/,([)\]])/g, '$1')).filter(Boolean);
}

// The text between the bracket that opens at index start and its match
function enclosed(text, start) {
  let depth = 0;
  for (let i = start; i < text.length; i++) {
    if (text[i] === '"') {
      i = text.indexOf('"', i + 1);
      continue;
    }
    if ('(['.includes(text[i])) depth++;
    if (')]'.includes(text[i]) && --depth === 0) return text.slice(start + 1, i);
  }
  throw new Error(`unbalanced bracket at ${start}`);
}

const labelOf = (arg) => arg.match(/^(\w+):/)?.[1];
const listOf = (value) => splitTopLevel(enclosed(value, 0));

// Everything a consumer of the manifest sees, normalized for comparison
function manifestShape(text) {
  const body = stripComments(text);
  const args = splitTopLevel(enclosed(body, body.indexOf('Package(') + 'Package'.length));
  const shape = { tools: text.split('\n')[0] };
  for (const arg of args) {
    const label = labelOf(arg);
    const value = arg.slice(label.length + 1);
    if (label === 'products') {
      shape.products = listOf(value);
    } else if (label === 'targets') {
      shape.targets = listOf(value)
        .filter((t) => !t.startsWith('.testTarget('))
        .map((t) => {
          if (!t.startsWith('.binaryTarget(')) return t;
          const kept = splitTopLevel(enclosed(t, '.binaryTarget'.length))
            .filter((a) => !['url', 'path', 'checksum'].includes(labelOf(a)));
          return `.binaryTarget(${kept.join(',')})`;
        });
    } else {
      shape[label] = value;
    }
  }
  return shape;
}

test('the generated manifest matches the dev manifest outside the tests and binary location', () => {
  const dev = manifestShape(readFileSync(DEV_MANIFEST, 'utf8'));
  assert.ok(dev.products?.length > 0, 'parsed no products from the dev manifest');
  assert.ok(dev.targets?.some((t) => t.includes('resources:')), 'parsed no resources from the dev manifest');
  assert.ok(dev.targets?.some((t) => t.startsWith('.binaryTarget(')), 'parsed no binary target from the dev manifest');
  for (const generated of [urlManifest(), pathManifest()]) {
    assert.deepEqual(manifestShape(generated), dev);
  }
});

test('the drift comparison sees each kind of change to the dev manifest', () => {
  const dev = readFileSync(DEV_MANIFEST, 'utf8');
  const changes = {
    'a resource': ['.copy("PrivacyInfo.xcprivacy"),', '.copy("PrivacyInfo.xcprivacy"),\n                .process("Extra.json"),'],
    'a dependency': ['dependencies: ["Coproduct"],', 'dependencies: ["Coproduct", "CoproductFFI"],'],
    'a target setting': ['name: "CoproductFFI",', 'name: "CoproductFFI",\n            swiftSettings: [.define("X")],'],
    'a platform': ['.iOS(.v15)', '.iOS(.v16)'],
    'the tools version': ['swift-tools-version: 6.0', 'swift-tools-version: 6.1'],
    'the language mode': ['swiftLanguageModes: [.v5]', 'swiftLanguageModes: [.v6]'],
    'a product': ['targets: ["CoproductLocation"]', 'targets: ["CoproductLocation", "CoproductFFI"]'],
    'the binary target name': ['name: "coproduct_ffi_uniffiFFI"', 'name: "Other"'],
    'a top-level setting': ['swiftLanguageModes: [.v5]', 'swiftLanguageModes: [.v5],\n    cxxLanguageStandard: .cxx17'],
  };
  const base = manifestShape(dev);
  for (const [what, [from, to]] of Object.entries(changes)) {
    assert.ok(dev.includes(from), `the dev manifest no longer contains ${from}`);
    assert.notDeepEqual(manifestShape(dev.replace(from, to)), base, `adding ${what} went unnoticed`);
  }
  // Test targets and comments are the dev manifest's own business
  const testOnly = dev.replace('.copy("Coproduct.storekit"),', '.copy("Coproduct.storekit"),\n                .copy("More.json"),');
  assert.deepEqual(manifestShape(testOnly), base);
  assert.deepEqual(manifestShape(dev.replace('// Generated UniFFI bindings.', '// Other words.')), base);
});
