#!/bin/bash
set -euo pipefail
ROOT="$PWD"
git clone --depth 1 --branch "${SEVENZIP_TAG:-26.00}" https://github.com/ip7z/7zip 7zip
cd 7zip/CPP/7zip/Bundles/Alone2
SDK="$(xcrun --sdk iphoneos --show-sdk-path)"
FLAGS="-arch arm64 -isysroot $SDK -miphoneos-version-min=16.0"
make -j4 -f ../../cmpl_mac_arm64.mak CC="clang $FLAGS" CXX="clang++ $FLAGS" CFLAGS_WARN_WALL="-Wall"
OUT=b/m_arm64
rm "$OUT/MainAr.o"
clang++ $FLAGS -O2 -DNDEBUG -D_REENTRANT -D_FILE_OFFSET_BITS=64 -D_LARGEFILE_SOURCE \
  -Dmain=sevenzip_main -c ../../UI/Console/MainAr.cpp -o "$OUT/MainAr.o"
mkdir -p "$ROOT/lib"
libtool -static -o "$ROOT/lib/lib7z.a" "$OUT"/*.o
