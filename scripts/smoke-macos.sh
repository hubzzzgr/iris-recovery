#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
if [[ "$(uname -m)" != arm64 ]]; then
  echo "Native smoke requires an Apple Silicon runner" >&2
  exit 1
fi
mkdir -p build/smoke
clang="$(xcrun --sdk macosx --find clang++)"
flags=(-std=c++20 -isysroot "$(xcrun --sdk macosx --show-sdk-path)" -fobjc-arc -fblocks -Wall -Wextra -Werror -Wno-unused-parameter -framework Foundation)
"$clang" "${flags[@]}" -dynamiclib tests/fixture.mm -o build/smoke/fixture.dylib
python3 tests/make-fixture-config.py build/smoke/fixture.dylib build/smoke/config
"$clang" "${flags[@]}" -dynamiclib -DIRIS_COMPANION_TESTING -I build/smoke/config Sources/IrisCompanion.mm -o build/smoke/companion.dylib
"$clang" "${flags[@]}" -dynamiclib -DIRIS_COMPANION_TESTING -I build/smoke/config/reject Sources/IrisCompanion.mm -o build/smoke/reject.dylib
"$clang" "${flags[@]}" -dynamiclib -DIRIS_COMPANION_TESTING -DIRIS_COMPANION_STATE_ONLY -I build/smoke/config Sources/IrisCompanion.mm -o build/smoke/state-only.dylib
"$clang" "${flags[@]}" tests/host.mm tests/network-checks.mm -o build/smoke/host
for mode in normal conflict reject state-only network-off; do
  library=companion
  [[ "$mode" != reject ]] || library=reject
  [[ "$mode" != state-only ]] || library=state-only
  IRIS_COMPANION_TEST_ROOT="$PWD/build/smoke/home-$mode" build/smoke/host \
    "$PWD/build/smoke/fixture.dylib" "$PWD/build/smoke/$library.dylib" "$mode"
done
