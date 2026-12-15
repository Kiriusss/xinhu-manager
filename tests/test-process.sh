#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
temp="$(mktemp -d)"
trap 'rm -rf "$temp"' EXIT
xcrun clang++ -std=c++20 -O2 -target arm64-apple-macos26.0 -c ProcessMeter.cpp -o "$temp/ProcessMeter.o"
xcrun swiftc -swift-version 6 -parse-as-library -target arm64-apple-macos26.0 \
    -import-objc-header ProcessMeter.h "$temp/ProcessMeter.o" -lc++ -framework AppKit \
    ProcessMeter.swift NetworkMeter.swift tests/ProcessSmoke.swift -o "$temp/process-smoke"
"$temp/process-smoke"
