#!/bin/zsh
# Builds ../../artifacts/tools/p2tool from p2tool.c: universal (Apple Silicon + Intel), runs on macOS 12 and newer.
# Needs Xcode or the Command Line Tools (clang); run.tool itself only uses the prebuilt binary.
set -eo pipefail
cd "${0:A:h}"
out="${1:-../../artifacts/tools/p2tool}"
xcrun -sdk macosx clang -arch arm64 -arch x86_64 -mmacosx-version-min=12.0 -O2 -Wall -Wextra -o "$out" p2tool.c 
codesign -f -s - "$out"
echo "built $out"
