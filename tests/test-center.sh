#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
temp="$(mktemp -d)"
trap 'rm -rf "$temp"' EXIT
ulimit -c 0
# Use the release build's native sensor modules, plus isolated short workloads.
BUILD_ROOT="$PWD/build-only"
source ./build-variant.sh
if [[ ! -f build-only/Hardware.o || ( "$XINHU_TABLET" != 1 && ! -f build-only/libxinhuinput.a ) ]]; then
  ./build.sh --build-only
fi
xcrun clang++ -std=c++20 -fobjc-arc -target arm64-apple-macos26.0 -O2 -DHX_BENCH_SMOKE \
  -c BenchCore.mm -o "$temp/BenchCore.o"
sed 's/^@main @MainActor$/@MainActor/' App.swift > "$temp/TestApp.swift"
sources=()
for file in *.swift; do
  case "$file" in
    App.swift) continue ;;
    Engine.swift|Modules.swift|Integrations.swift|ModeRelay.swift|InputConfig.swift)
      if [[ "$XINHU_TABLET" == 1 ]]; then continue; fi ;;
  esac
  sources+=("$file")
done
sdk="$(xcrun --sdk macosx --show-sdk-path)"
if ! xcrun --find actool >/dev/null 2>&1 && xcrun --sdk macosx26.5 --show-sdk-path >/dev/null 2>&1; then
  sdk="$(xcrun --sdk macosx26.5 --show-sdk-path)"
fi
xcrun swiftc -sdk "$sdk" -swift-version 6 -parse-as-library -target arm64-apple-macos26.0 \
  -import-objc-header Bridge.h build-only/{Hardware,Energy,ProcessMeter}.o "${VARIANT_ARGS[@]}" \
  "$temp/BenchCore.o" -lc++ -lsqlite3 -framework Carbon -framework IOKit -framework SwiftUI -framework AppKit \
  -framework ServiceManagement -framework Metal "$temp/TestApp.swift" tests/center-smoke.swift \
  "${sources[@]}" -o "$temp/check"
TMPDIR="$temp" "$temp/check" "$@"
