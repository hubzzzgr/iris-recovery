#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p build
python3 scripts/generate.py --check
python3 tests/test-config.py
python3 scripts/prepare-runtime-login-patch.py --check
{
  xcodebuild -version
  xcrun --sdk iphoneos --show-sdk-version
  xcrun --sdk iphoneos clang++ --version
} > build/toolchain.txt
build_variant() {
  output_dir="$1"
  shift
  mkdir -p "$output_dir"
  xcrun --sdk iphoneos clang++ -std=c++20 -arch arm64 -miphoneos-version-min=15.0 \
  -isysroot "$(xcrun --sdk iphoneos --show-sdk-path)" \
  -fobjc-arc -fblocks -fvisibility=hidden -Wall -Wextra -Werror -Wno-unused-parameter \
  -I Sources -dynamiclib Sources/IrisCompanion.mm Sources/RuntimeLoginPatch.mm Sources/LoginPatchPages.S -framework Foundation \
  -Wl,-sectalign,__TEXT,__iris_patch,0x4000 \
  -Wl,-install_name,@rpath/IrisCompanion.dylib -Wl,-dead_strip \
  -Wl,-exported_symbol,_IrisCompanionStop "$@" -o "$output_dir/IrisCompanion.dylib"
  codesign --force --sign - "$output_dir/IrisCompanion.dylib"
  codesign --verify --strict --verbose=2 "$output_dir/IrisCompanion.dylib"
  file "$output_dir/IrisCompanion.dylib" | tee "$output_dir/file.txt"
  lipo "$output_dir/IrisCompanion.dylib" -verify_arch arm64
  otool -L "$output_dir/IrisCompanion.dylib" > "$output_dir/dependencies.txt"
  nm -gU "$output_dir/IrisCompanion.dylib" > "$output_dir/exports.txt"
  grep -q '_IrisCompanionStop' "$output_dir/exports.txt"
  shasum -a 256 "$output_dir/IrisCompanion.dylib" > "$output_dir/SHA256SUMS"
}
build_variant build
build_variant build/state-only -DIRIS_COMPANION_STATE_ONLY
cp config/diagnostics/state-only.json build/state-only/IrisCompanion.json
cp config/runtime.example.json build/IrisCompanion.json
mkdir -p build/diagnostics
cp config/diagnostics/*.json build/diagnostics/
cp README.md build/README.md
