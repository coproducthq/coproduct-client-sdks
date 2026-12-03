#!/usr/bin/env bash
# Prove the staged iOS release survives the handoff between CI jobs byte for
# byte and mode for mode, that pack carries only what the publish reads, and
# that an archive able to write anything but plain files and directories under
# stage/ is refused before anything is extracted
#
# Portable: runs on macOS and Linux with tar, git, and node. The hostile
# archives are written by a small ustar writer in node, so no other tool is
# needed to build them
set -uo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)"
HANDOFF="$REPO_ROOT/scripts/release/ios/handoff.sh"
ZIP_NAME=coproduct_ffi_uniffiFFI.xcframework.zip

fail=0
T="$(mktemp -d "${TMPDIR:-/tmp}/coproduct-ios-handoff-test.XXXXXX")"
trap 'rm -rf "$T"' EXIT

ok() { printf '  ok   %s\n' "$1"; }
bad() { printf '  FAIL %s\n' "$1"; fail=1; }

sha_of() {
    if command -v sha256sum >/dev/null 2>&1; then
        sha256sum "$1" | awk '{print $1}'
    else
        shasum -a 256 "$1" | awk '{print $1}'
    fi
}
mode_of() { node -e 'process.stdout.write((require("fs").statSync(process.argv[1]).mode & 0o777).toString(8))' "$1"; }

# Nothing extracted means the directory was never created or is still empty
nothing_in() { [[ ! -e "$1" ]] || [[ -z "$(ls -A "$1")" ]]; }

# --- a tiny stage --------------------------------------------------------------
# The shape stage-mirror.sh writes, including the local/ copy the gates build
# against, which the publish never reads
make_stage() { # dir
    local s="$1"
    mkdir -p "$s/mirror/Sources/Coproduct" "$s/mirror/scripts" "$s/local/Sources"
    printf '// swift-tools-version: 6.0\n' > "$s/mirror/Package.swift"
    printf 'public let x = 1\n' > "$s/mirror/Sources/Coproduct/X.swift"
    printf '#!/bin/sh\necho tool\n' > "$s/mirror/scripts/tool"
    printf 'PK\003\004fixture zip\n' > "$s/$ZIP_NAME"
    sha_of "$s/$ZIP_NAME" > "$s/checksum"
    printf 'local only\n' > "$s/local/Sources/L.swift"
    chmod 644 "$s/mirror/Package.swift" "$s/mirror/Sources/Coproduct/X.swift" "$s/$ZIP_NAME" "$s/checksum"
    chmod 755 "$s/mirror/scripts/tool"
}
SRC="$T/src/stage"
make_stage "$SRC"

echo "round trip"

TAR="$T/ios-stage.tar"
packed="$(bash "$HANDOFF" pack "$SRC" "$TAR" 2>"$T/pack.err")"; rc=$?
if [[ $rc -eq 0 && "$packed" =~ ^[0-9a-f]{64}$ && "$packed" == "$(sha_of "$TAR")" ]]; then
    ok 'pack prints the SHA-256 of the tar it wrote, and nothing else'
else
    bad "pack exited $rc and printed: $packed"
    sed 's/^/       /' "$T/pack.err" | tail -5
fi
if grep -q -x 'COPRODUCT_IOS_HANDOFF_STATUS pass=true' "$T/pack.err"; then
    ok 'pack prints its status line on stderr'
else
    bad 'pack printed no status line on stderr'
fi

names="$(tar -tf "$TAR" 2>/dev/null | sed 's,/$,,' | LC_ALL=C sort | tr '\n' ' ')"
want="stage stage/checksum stage/$ZIP_NAME stage/mirror stage/mirror/Package.swift stage/mirror/Sources stage/mirror/Sources/Coproduct stage/mirror/Sources/Coproduct/X.swift stage/mirror/scripts stage/mirror/scripts/tool "
if [[ "$names" == "$want" ]]; then
    ok 'the tar holds the mirror tree, the asset, and its checksum, and not local/'
else
    bad "the tar holds: $names"
fi

# Under umask 077 an extraction that drops the archived modes turns 644 into
# 600, so the mode checks below only pass if unpack restores them
RT="$T/rt"
out="$(umask 077 && bash "$HANDOFF" unpack "$TAR" "$packed" "$RT" 2>&1)"; rc=$?
if [[ $rc -eq 0 ]] && printf '%s\n' "$out" | grep -q -x 'COPRODUCT_IOS_HANDOFF_STATUS pass=true'; then
    ok 'unpack accepts the tar pack wrote'
else
    bad "unpack exited $rc"
    printf '%s\n' "$out" | tail -5 | sed 's/^/       /'
fi
if printf '%s\n' "$out" | grep -q -E '^-rwxr-xr-x .*stage/mirror/scripts/tool$'; then
    ok 'unpack lists every header before extracting'
else
    bad 'unpack printed no header listing'
fi
m1="$(mode_of "$RT/stage/mirror/scripts/tool" 2>/dev/null)"
m2="$(mode_of "$RT/stage/$ZIP_NAME" 2>/dev/null)"
if [[ "$m1" == 755 && "$m2" == 644 ]]; then
    ok 'file modes come through unchanged'
else
    bad "the modes came back as ${m1:-missing} and ${m2:-missing}, not 755 and 644"
fi
if diff -r "$SRC/mirror" "$RT/stage/mirror" >/dev/null && cmp -s "$SRC/$ZIP_NAME" "$RT/stage/$ZIP_NAME" \
        && cmp -s "$SRC/checksum" "$RT/stage/checksum" && [[ ! -e "$RT/stage/local" ]]; then
    ok 'the mirror tree, the asset, and the checksum come through byte for byte'
else
    bad 'the unpacked stage differs from the one packed'
fi

echo "what pack requires"

for missing in mirror/Package.swift "$ZIP_NAME" checksum; do
    s="$T/missing-${missing//\//-}/stage"
    make_stage "$s"
    rm "$s/$missing"
    out="$(bash "$HANDOFF" pack "$s" "$T/missing.tar" 2>&1)"; rc=$?
    if [[ $rc -ne 0 ]] && printf '%s' "$out" | grep -q -F "$missing"; then
        ok "pack refuses a stage with no $missing, naming it"
    else
        bad "pack of a stage with no $missing exited $rc"
        printf '%s\n' "$out" | tail -3 | sed 's/^/       /'
    fi
done
s="$T/linked/stage"
make_stage "$s"
ln -s /etc/hosts "$s/mirror/link"
out="$(bash "$HANDOFF" pack "$s" "$T/linked.tar" 2>&1)"; rc=$?
if [[ $rc -ne 0 ]] && printf '%s' "$out" | grep -q -F 'symlink'; then
    ok 'pack refuses a mirror tree that holds a symlink, so the building job fails'
else
    bad "pack of a mirror tree with a symlink exited $rc"
fi
s="$T/dotgit/stage"
make_stage "$s"
mkdir -p "$s/mirror/.git"
printf '[core]\n' > "$s/mirror/.git/config"
out="$(bash "$HANDOFF" pack "$s" "$T/dotgit.tar" 2>&1)"; rc=$?
if [[ $rc -ne 0 ]] && printf '%s' "$out" | grep -q -F 'stage/mirror/.git/config: hidden path component'; then
    ok 'pack refuses a mirror tree that holds mirror/.git/config, naming it'
else
    bad "pack of a mirror tree with mirror/.git/config exited $rc"
    printf '%s\n' "$out" | tail -3 | sed 's/^/       /'
fi

echo "the recorded hash"

WRONG="$T/wrong"
out="$(bash "$HANDOFF" unpack "$TAR" "$(printf '0%.0s' $(seq 1 64))" "$WRONG" 2>&1)"; rc=$?
if [[ $rc -ne 0 ]] && printf '%s' "$out" | grep -q 'SHA-256' && nothing_in "$WRONG"; then
    ok 'a wrong SHA-256 fails with nothing extracted'
else
    bad "a wrong SHA-256 exited $rc or extracted something"
fi
out="$(bash "$HANDOFF" unpack "$TAR" "" "$WRONG" 2>&1)"; rc=$?
if [[ $rc -ne 0 ]] && nothing_in "$WRONG"; then
    ok 'an empty SHA-256 fails with nothing extracted'
else
    bad "an empty SHA-256 exited $rc or extracted something"
fi

echo "unsafe entries"

# A minimal ustar writer, so each archive can hold exactly the entry under
# test. Every archive is otherwise a valid handoff
cat > "$T/maketar.mjs" <<'JS'
import { writeFileSync } from 'node:fs';
const [kind, path] = process.argv.slice(2);
const zip = 'coproduct_ffi_uniffiFFI.xcframework.zip';
const blocks = [];
const field = (buf, off, len, text) => buf.write(text, off, Math.min(len, Buffer.byteLength(text)), 'utf8');
const octal = (n, len) => n.toString(8).padStart(len - 1, '0') + '\0';
function add(name, { data = 'x\n', type = '0', link = '', mode = 0o644 } = {}) {
  const body = type === '0' ? Buffer.from(data) : Buffer.alloc(0);
  const h = Buffer.alloc(512);
  field(h, 0, 100, name);
  field(h, 100, 8, octal(type === '5' ? 0o755 : mode, 8));
  field(h, 108, 8, octal(0, 8));
  field(h, 116, 8, octal(0, 8));
  field(h, 124, 12, octal(body.length, 12));
  field(h, 136, 12, octal(1700000000, 12));
  field(h, 148, 8, '        ');
  field(h, 156, 1, type);
  field(h, 157, 100, link);
  field(h, 257, 6, 'ustar\0');
  field(h, 263, 2, '00');
  let sum = 0;
  for (const b of h) sum += b;
  field(h, 148, 8, sum.toString(8).padStart(6, '0') + '\0 ');
  blocks.push(h, body, Buffer.alloc((512 - (body.length % 512)) % 512));
}
add('stage/', { type: '5' });
add('stage/mirror/', { type: '5' });
// Every handoff must carry the manifest, so leaving it out is a case too
if (kind !== 'nopackage') add('stage/mirror/Package.swift', { data: '// swift-tools-version: 6.0\n' });
add(`stage/${zip}`, { data: 'zip\n' });
add('stage/checksum', { data: '0'.repeat(64) + '\n' });
const kinds = {
  none: () => {},
  symlink: () => add('stage/mirror/link', { type: '2', link: '../../../escaped' }),
  hardlink: () => add('stage/mirror/hard', { type: '1', link: 'stage/mirror/Package.swift' }),
  dotdot: () => add('stage/../x'),
  absolute: () => add('/abs'),
  device: () => add('stage/mirror/dev', { type: '3' }),
  duplicate: () => add('stage/mirror/Package.swift', { data: 'second\n' }),
  stray: () => add('elsewhere/file'),
  local: () => add('stage/local/L.swift'),
  nonascii: () => add('stage/mirror/café.swift'),
  nopackage: () => {},
  dotgit: () => { add('stage/mirror/.git/', { type: '5' }); add('stage/mirror/.git/config', { data: '[core]\n' }); },
};
if (!(kind in kinds)) throw new Error(`unknown kind ${kind}`);
kinds[kind]();
writeFileSync(path, Buffer.concat([...blocks, Buffer.alloc(1024)]));
JS
make_tar() { node "$T/maketar.mjs" "$1" "$2"; }

for case_ in "symlink:symlink" "hardlink:hard link" "dotdot:parent directory" \
             "absolute:absolute path" "device:device" "duplicate:duplicate" \
             "stray:outside stage/" "local:outside stage/" "nonascii:escaped name" \
             "nopackage:stage/mirror/Package.swift: missing" \
             "dotgit:stage/mirror/.git/config: hidden path component"; do
    kind="${case_%%:*}" reason="${case_#*:}"
    bad_tar="$T/bad-$kind.tar"
    make_tar "$kind" "$bad_tar" || { bad "could not build the $kind archive"; continue; }
    dest="$T/bad-$kind/dest"
    out="$(bash "$HANDOFF" unpack "$bad_tar" "$(sha_of "$bad_tar")" "$dest" 2>&1)"; rc=$?
    if [[ $rc -ne 0 ]] && printf '%s' "$out" | grep -q -F "$reason" \
            && nothing_in "$dest" && [[ ! -e "$T/bad-$kind/x" && ! -e /abs ]]; then
        ok "the $kind archive fails, naming its entry, with nothing extracted"
    else
        bad "the $kind archive exited $rc, or did not say \"$reason\", or extracted something"
        printf '%s\n' "$out" | tail -3 | sed 's/^/       /'
    fi
done

# The non-ASCII case runs under a UTF-8 locale too, the one a caller is most
# likely to have, where a tar would print the name unescaped if left to it
out="$(LC_ALL=en_US.UTF-8 LANG=en_US.UTF-8 bash "$HANDOFF" unpack "$T/bad-nonascii.tar" \
    "$(sha_of "$T/bad-nonascii.tar")" "$T/bad-nonascii/utf8" 2>&1)"; rc=$?
if [[ $rc -ne 0 ]] && printf '%s' "$out" | grep -q -F 'escaped name' && nothing_in "$T/bad-nonascii/utf8"; then
    ok 'a non-ASCII name is refused under a UTF-8 locale too'
else
    bad "a non-ASCII name under a UTF-8 locale exited $rc"
    printf '%s\n' "$out" | tail -3 | sed 's/^/       /'
fi

# The control: the same writer with no unsafe entry unpacks, so the failures
# above are the entries and not the writer
make_tar none "$T/clean.tar"
out="$(bash "$HANDOFF" unpack "$T/clean.tar" "$(sha_of "$T/clean.tar")" "$T/clean/dest" 2>&1)"; rc=$?
if [[ $rc -eq 0 && -f "$T/clean/dest/stage/mirror/Package.swift" ]]; then
    ok 'the same archive with no unsafe entry unpacks'
else
    bad "the control archive exited $rc"
    printf '%s\n' "$out" | tail -3 | sed 's/^/       /'
fi

# A directory that already holds something could redirect the extraction
mkdir -p "$T/busy"
ln -s "$T/elsewhere" "$T/busy/stage"
out="$(bash "$HANDOFF" unpack "$TAR" "$packed" "$T/busy" 2>&1)"; rc=$?
if [[ $rc -ne 0 && ! -e "$T/elsewhere" ]]; then
    ok 'unpack refuses a directory that is not empty'
else
    bad "unpack into a non-empty directory exited $rc"
fi

[[ "$fail" -eq 0 ]] || { echo "handoff.test: FAIL" >&2; exit 1; }
echo "handoff.test: PASS"
