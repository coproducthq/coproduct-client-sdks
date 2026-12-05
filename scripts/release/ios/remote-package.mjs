#!/usr/bin/env node
// Points a consumer app's Xcode project at the published mirror instead of
// the local staged package, so the app resolves the SDK the way a developer's
// app does. The local package reference becomes a remote one pinned to one
// exact version, and the Coproduct product dependency gains the package line
// a remote reference needs, which a local one goes without
//
// Usage: remote-package.mjs <project.pbxproj> <version>
//   Rewrites the file in place, or exits non-zero and leaves it unchanged
import { readFileSync, realpathSync, writeFileSync } from 'node:fs';
import { fileURLToPath } from 'node:url';

const MIRROR = 'https://github.com/coproducthq/coproduct-ios-sdk';
const STABLE = /^\d+\.\d+\.\d+$/;
const LOCAL_SECTION =
  /\/\* Begin XCLocalSwiftPackageReference section \*\/\n([\s\S]*?)\/\* End XCLocalSwiftPackageReference section \*\/\n/;
const LOCAL_OBJECT = /^\t\t([0-9A-F]{24}) \/\* (XCLocalSwiftPackageReference "[^"\n]*") \*\/ = \{$/gm;
const PRODUCT =
  /(\t\t[0-9A-F]{24} \/\* Coproduct \*\/ = \{\n\t\t\tisa = XCSwiftPackageProductDependency;\n)(\t\t\tproductName = Coproduct;\n\t\t\};)/g;

export function toRemotePackage(text, version) {
  if (!STABLE.test(version ?? '')) throw new Error(`version must be X.Y.Z, got '${version}'`);

  const section = LOCAL_SECTION.exec(text);
  const locals = section ? [...section[1].matchAll(LOCAL_OBJECT)] : [];
  if (locals.length !== 1) {
    throw new Error(`expected exactly one local package reference, found ${locals.length}`);
  }
  const [, id, localComment] = locals[0];
  const remoteComment = `${id} /* XCRemoteSwiftPackageReference "coproduct-ios-sdk" */`;

  const products = [...text.matchAll(PRODUCT)];
  if (products.length !== 1) {
    throw new Error(`expected exactly one Coproduct product dependency with no package line, found ${products.length}`);
  }

  const remoteSection = `/* Begin XCRemoteSwiftPackageReference section */
\t\t${remoteComment} = {
\t\t\tisa = XCRemoteSwiftPackageReference;
\t\t\trepositoryURL = "${MIRROR}";
\t\t\trequirement = {
\t\t\t\tkind = exactVersion;
\t\t\t\tversion = ${version};
\t\t\t};
\t\t};
/* End XCRemoteSwiftPackageReference section */
`;
  return text
    .replace(LOCAL_SECTION, () => remoteSection)
    .replace(PRODUCT, (_, head, tail) => `${head}\t\t\tpackage = ${remoteComment};\n${tail}`)
    .replaceAll(`${id} /* ${localComment} */`, remoteComment);
}

function main(argv) {
  const [file, version] = argv;
  if (!file || !version) {
    console.error('usage: remote-package.mjs <project.pbxproj> <version>');
    return 2;
  }
  writeFileSync(file, toRemotePackage(readFileSync(file, 'utf8'), version));
  return 0;
}

function isMain() {
  try {
    return realpathSync(process.argv[1]) === realpathSync(fileURLToPath(import.meta.url));
  } catch {
    return false;
  }
}

if (isMain()) {
  try {
    process.exitCode = main(process.argv.slice(2));
  } catch (error) {
    console.error(`ERROR: ${error.message}`);
    process.exitCode = 1;
  }
}
