#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
temp="$(mktemp -d)"
trap 'rm -rf "$temp"' EXIT
ulimit -c 0
xcrun swiftc -swift-version 6 -parse-as-library -target arm64-apple-macos26.0 \
    -D CLEANER_TESTING CleanerEngine.swift CleanerPage.swift LargeFileScan.swift LargeFilePage.swift FoxStyle.swift tests/cleaner-smoke.swift -o "$temp/cleaner-smoke"
"$temp/cleaner-smoke"
