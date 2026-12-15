#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
temp="$(mktemp -d)"
trap 'rm -rf "$temp"' EXIT
xcrun swiftc -swift-version 6 -O -parse-as-library -target arm64-apple-macos26.0 \
    HardwareProfile.swift ExtraSensors.swift tests/hardware-smoke.swift -o "$temp/hardware-smoke"
"$temp/hardware-smoke" "$@"
