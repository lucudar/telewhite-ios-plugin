#!/bin/bash
set -euo pipefail

SDK=$(xcrun --sdk iphoneos --show-sdk-path)
mkdir -p out

xcrun --sdk iphoneos clang \
  -arch arm64 \
  -isysroot "$SDK" \
  -miphoneos-version-min=15.0 \
  -dynamiclib \
  -fobjc-arc \
  -O2 \
  -Wall -Wextra -Wno-unused-parameter \
  -DTW_VERSION_STRING="\"$(cat VERSION)\"" \
  -framework Foundation -framework UIKit \
  -install_name @rpath/Telewhite.dylib \
  -o out/Telewhite.dylib \
  src/*.m

codesign -f -s - out/Telewhite.dylib
file out/Telewhite.dylib
shasum -a 256 out/Telewhite.dylib
