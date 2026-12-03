#!/usr/bin/env node
// The one generator for the iOS SDK's published Package.swift. The mirror gets
// the url form, and the local gates get the path form, so both come from the
// same text and can differ only in where the binary target is fetched from
//
// Usage:
//   node manifest.mjs render --version V --checksum C
//   node manifest.mjs render --path P
//   node manifest.mjs check <Package.swift> --version V --zip <file>
//   node manifest.mjs same-outside-binary <url Package.swift> <path Package.swift>
import { createHash } from 'node:crypto';
import { readFileSync } from 'node:fs';
import { basename } from 'node:path';
import { fileURLToPath } from 'node:url';

export const MIRROR = 'https://github.com/coproducthq/coproduct-ios-sdk';
export const BINARY = 'coproduct_ffi_uniffiFFI';
export const ASSET = `${BINARY}.xcframework.zip`;
export const PRODUCTS = ['Coproduct', 'CoproductLocation'];
const TOOLS_LINE = '// swift-tools-version: 6.0';
const STABLE = /^\d+\.\d+\.\d+$/;
const SHA256 = /^[0-9a-f]{64}$/;
const BINARY_BLOCK = /^( *)\.binaryTarget\(\n[\s\S]*?\n\1\),\n/m;
const LOCATION_LINE = /^ *(url|checksum|path): ".*",?\n/gm;

export function releaseUrl(version) {
  if (!STABLE.test(version)) throw new Error(`version must be X.Y.Z, got '${version}'`);
  return `${MIRROR}/releases/download/${version}/${ASSET}`;
}

function binaryTarget(binary) {
  if (binary && 'path' in binary) {
    if (!binary.path) throw new Error('binary.path is empty');
    return `            path: "${binary.path}"`;
  }
  if (!binary || !binary.url) throw new Error('binary needs { url, checksum } or { path }');
  if (!SHA256.test(binary.checksum ?? '')) throw new Error(`checksum must be 64 hex characters, got '${binary.checksum}'`);
  return `            url: "${binary.url}",\n            checksum: "${binary.checksum}"`;
}

export function renderManifest({ binary }) {
  return `${TOOLS_LINE}
// Generated from coproduct-client-sdks, where the SDK is developed. Edit it there

import PackageDescription

let package = Package(
    name: "Coproduct",
    platforms: [
        .iOS(.v15)
    ],
    products: [
        .library(
            name: "Coproduct",
            targets: ["Coproduct"]
        ),
        .library(
            name: "CoproductLocation",
            targets: ["CoproductLocation"]
        ),
    ],
    targets: [
        .binaryTarget(
            name: "${BINARY}",
${binaryTarget(binary)}
        ),
        // Generated bindings, kept out of the products so a plain import of
        // Coproduct does not surface the raw generated API
        .target(
            name: "CoproductFFI",
            dependencies: ["${BINARY}"]
        ),
        .target(
            name: "Coproduct",
            dependencies: ["CoproductFFI"],
            resources: [
                .copy("PrivacyInfo.xcprivacy"),
            ]
        ),
        .target(
            name: "CoproductLocation",
            dependencies: ["Coproduct"],
            resources: [
                .copy("PrivacyInfo.xcprivacy"),
            ]
        ),
    ],
    swiftLanguageModes: [.v5]
)
`;
}

const binaryBlocks = (text) => text.match(new RegExp(BINARY_BLOCK.source, 'gm')) ?? [];

// True when the two manifests are identical once the binary target's url,
// checksum, and path lines are set aside, which is the only place the mirror
// and the local gates may differ
export function diffOutsideBinary(urlText, pathText) {
  const strip = (text) => {
    if (binaryBlocks(text).length !== 1) return null;
    return text.replace(BINARY_BLOCK, (block) => block.replace(LOCATION_LINE, ''));
  };
  const a = strip(urlText);
  const b = strip(pathText);
  return a !== null && b !== null && a === b;
}

const productsBlock = (text) => {
  const start = text.search(/^ {4}products: \[/m);
  const end = text.search(/^ {4}targets: \[/m);
  if (start < 0 || end < start) return null;
  return text.slice(start, end);
};

// Every reason the text is not the manifest a release of this version and
// checksum should ship. An empty list means it is
export function checkShipped(text, { version, checksum, asset }) {
  const problems = [];
  const firstLine = text.split('\n')[0];
  if (firstLine !== TOOLS_LINE) {
    problems.push(`first line is '${firstLine}', expected '${TOOLS_LINE}' so Xcode 16 can read it`);
  }

  const blocks = binaryBlocks(text);
  if (blocks.length !== 1) {
    problems.push(`expected one binaryTarget, found ${blocks.length}`);
  } else {
    const block = blocks[0];
    if (!block.includes(`name: "${BINARY}"`)) problems.push(`the binary target is not named ${BINARY}`);
    if (/^ *path: /m.test(block)) problems.push('the binary target uses a local path, not the release url');
    const url = block.match(/^ *url: "([^"]*)"/m)?.[1];
    const parts = url?.match(/^https:\/\/github\.com\/coproducthq\/coproduct-ios-sdk\/releases\/download\/([^/]+)\/([^/]+)$/);
    if (!url) {
      problems.push('the binary target has no url');
    } else if (!parts) {
      problems.push(`url ${url} is not a ${MIRROR} release asset`);
    } else {
      if (parts[1] !== version) problems.push(`url version segment is ${parts[1]}, expected ${version}`);
      if (parts[2] !== asset) problems.push(`url asset is ${parts[2]}, expected ${asset}`);
      if (parts[2] !== ASSET) problems.push(`url asset is ${parts[2]}, the release asset is named ${ASSET}`);
    }
    const shipped = block.match(/^ *checksum: "([^"]*)"/m)?.[1];
    if (shipped !== checksum) problems.push(`checksum is ${shipped ?? 'missing'}, the zip's is ${checksum}`);
  }

  const products = productsBlock(text);
  if (products === null) {
    problems.push('no products list');
  } else {
    if (products.includes('"CoproductFFI"')) problems.push('CoproductFFI is listed in the products');
    const names = [...products.matchAll(/name: "([^"]*)"/g)].map((m) => m[1]);
    if (names.join(',') !== PRODUCTS.join(',')) {
      problems.push(`products are [${names.join(', ')}], expected [${PRODUCTS.join(', ')}]`);
    }
  }
  if (text.includes('testTarget')) problems.push('the manifest declares a test target');

  if (problems.length === 0 && STABLE.test(version) && SHA256.test(checksum ?? '')) {
    const expected = renderManifest({ binary: { url: releaseUrl(version), checksum } });
    if (text !== expected) problems.push('the manifest has drifted from the generated one');
  }
  return problems;
}

function option(args, name) {
  const i = args.indexOf(name);
  if (i < 0 || i + 1 >= args.length) throw new Error(`missing ${name}`);
  return args[i + 1];
}

function main(argv) {
  const [command, ...args] = argv;
  if (command === 'render') {
    const binary = args.includes('--path')
      ? { path: option(args, '--path') }
      : { url: releaseUrl(option(args, '--version')), checksum: option(args, '--checksum') };
    process.stdout.write(renderManifest({ binary }));
    return 0;
  }
  if (command === 'check') {
    const [file] = args;
    const zip = option(args, '--zip');
    const checksum = createHash('sha256').update(readFileSync(zip)).digest('hex');
    const problems = checkShipped(readFileSync(file, 'utf8'), {
      version: option(args, '--version'),
      checksum,
      asset: basename(zip),
    });
    for (const p of problems) console.error(`ERROR: ${p}`);
    return problems.length === 0 ? 0 : 1;
  }
  if (command === 'same-outside-binary') {
    const [urlFile, pathFile] = args;
    if (diffOutsideBinary(readFileSync(urlFile, 'utf8'), readFileSync(pathFile, 'utf8'))) return 0;
    console.error(`ERROR: ${urlFile} and ${pathFile} differ outside the binary target`);
    return 1;
  }
  console.error('usage: manifest.mjs render (--version V --checksum C | --path P)');
  console.error('       manifest.mjs check <Package.swift> --version V --zip <file>');
  console.error('       manifest.mjs same-outside-binary <url Package.swift> <path Package.swift>');
  return 2;
}

if (process.argv[1] === fileURLToPath(import.meta.url)) {
  try {
    process.exitCode = main(process.argv.slice(2));
  } catch (error) {
    console.error(`ERROR: ${error.message}`);
    process.exitCode = 1;
  }
}
