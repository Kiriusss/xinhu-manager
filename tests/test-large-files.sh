#!/bin/bash
set -euo pipefail
umask 077
cd "$(dirname "$0")/.."
# A private path with no symlink components. The test never uses the login home.
temp="$(mktemp -d /private/tmp/xinhu-large-files.XXXXXXXX)"
trap '/bin/rm -rf "$temp"' EXIT
ulimit -c 0
xcrun swiftc -swift-version 6 -parse-as-library -target arm64-apple-macos26.0 \
  LargeFileScan.swift tests/large-files-smoke.swift -o "$temp/check"
"$temp/check" "$temp"
