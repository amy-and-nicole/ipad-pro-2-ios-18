#!/bin/zsh
# Builds camfix.dylib from camfix.c (needs Xcode or the Command Line Tools: clang, codesign).
# There's no iOS SDK needed: it's built for macOS arm64 and retagged as iOS, which works because it only
# imports libSystem symbols that iOS exports too (_dyld_register_func_for_add_image, getsectiondata,
# mach_task_self_, syslog, vm_page_size, vm_protect).
# -mmacosx-version-min=12.0 gives chained fixups, so a missing import fails at load, not at call.
# Usage: ./build.sh [out]   (default: ../../artifacts/camfix.dylib, the file run.tool installs)
set -eo pipefail
cd "${0:A:h}"
out="${1:-../../artifacts/camfix.dylib}"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

xcrun -sdk macosx clang -dynamiclib -arch arm64 -mmacosx-version-min=12.0 -O2 -Wall -Wl,-no_warn_inits \
	-install_name /usr/lib/camfix.dylib -o "$tmp/camfix.dylib" camfix.c

# LC_BUILD_VERSION (0x32) -> platform 2 (iOS), minos 15.0, sdk 18.0
python3 -I - "$tmp/camfix.dylib" <<'PY'
import struct, sys
p = sys.argv[1]; d = bytearray(open(p, 'rb').read())
assert struct.unpack_from('<I', d, 0)[0] == 0xfeedfacf, 'not a thin 64-bit Mach-O'
ncmds = struct.unpack_from('<I', d, 16)[0]; off = 32; n = 0
for _ in range(ncmds):
    cmd, sz = struct.unpack_from('<II', d, off)
    if cmd == 0x32:
        struct.pack_into('<III', d, off + 8, 2, 0x000f0000, 0x00120000); n += 1
    off += sz
assert n == 1, 'no LC_BUILD_VERSION'
open(p, 'wb').write(d)
PY

codesign -f -s - -i com.apple.camfix "$tmp/camfix.dylib"
mv "$tmp/camfix.dylib" "$out"
echo "built $out"
