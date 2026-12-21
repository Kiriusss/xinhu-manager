#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
temp="$(mktemp -d)"
trap 'rm -rf "$temp"' EXIT
sdk="$(xcrun --sdk macosx --show-sdk-path)"
if ! xcrun --find actool >/dev/null 2>&1 && xcrun --sdk macosx26.5 --show-sdk-path >/dev/null 2>&1; then
  sdk="$(xcrun --sdk macosx26.5 --show-sdk-path)"
fi
xcrun swiftc -sdk "$sdk" -swift-version 6 -O -parse-as-library -target arm64-apple-macos26.0 \
    -import-objc-header OPDProtocol.h OPD.swift HardwareProfile.swift ExtraSensors.swift \
    tests/hardware-smoke.swift -o "$temp/hardware-smoke"
"$temp/hardware-smoke" "$@"
