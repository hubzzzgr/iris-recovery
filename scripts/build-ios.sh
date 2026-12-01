#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p build
python3 scripts/generate.py --check
python3 tests/test-config.py
{
  xcodebuild -version
  xcrun --sdk iphoneos --show-sdk-version
  xcrun --sdk iphoneos clang++ --version
} > build/toolchain.txt
xcrun --sdk iphoneos clang++ -std=c++20 -arch arm64 -miphoneos-version-min=15.0 \
  -isysroot "$(xcrun --sdk iphoneos --show-sdk-path)" \
  -fobjc-arc -fblocks -fvisibility=hidden -Wall -Wextra -Werror -Wno-unused-parameter \
  -I Sources -dynamiclib Sources/IrisCompanion.mm -framework Foundation \
  -Wl,-install_name,@rpath/IrisCompanion.dylib -Wl,-dead_strip \
  -Wl,-exported_symbol,_IrisCompanionStop -o build/IrisCompanion.dylib
codesign --force --sign - build/IrisCompanion.dylib
codesign --verify --strict --verbose=2 build/IrisCompanion.dylib
file build/IrisCompanion.dylib | tee build/file.txt
lipo build/IrisCompanion.dylib -verify_arch arm64
otool -L build/IrisCompanion.dylib > build/dependencies.txt
nm -gU build/IrisCompanion.dylib > build/exports.txt
grep -q '_IrisCompanionStop' build/exports.txt
shasum -a 256 build/IrisCompanion.dylib > build/SHA256SUMS
cp config/runtime.example.json build/IrisCompanion.json
mkdir -p build/diagnostics
cp config/diagnostics/*.json build/diagnostics/
cp README.md build/README.md
