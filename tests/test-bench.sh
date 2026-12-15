#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
# Short, isolated checks only. Cap CPU at two workers, memory at 8 MiB,
# disk at 8 MiB and time each synthetic benchmark for only 60 ms.
xcrun clang++ -std=c++20 -O2 -fobjc-arc -target arm64-apple-macos26.0 -DHX_BENCH_SMOKE \
    -c BenchCore.mm -o "$tmp/BenchCore.o"
xcrun swiftc -swift-version 6 -parse-as-library -target arm64-apple-macos26.0 \
    -import-objc-header BenchCore.h "$tmp/BenchCore.o" -lc++ -framework Metal \
    BenchEngine.swift tests/bench-smoke.swift -o "$tmp/bench-smoke"
TMPDIR="$tmp" "$tmp/bench-smoke"
test -z "$(find "$tmp" -name 'xinhu-test.*' -print -quit)"
