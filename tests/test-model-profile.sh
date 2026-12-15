#!/bin/bash
set -euo pipefail
umask 077
cd "$(dirname "$0")/.."
temp="$(mktemp -d)"
trap 'rm -rf "$temp"' EXIT
ulimit -c 0
xcrun swiftc -swift-version 6 -parse-as-library -target arm64-apple-macos26.0 \
  Engine.swift tests/model-profile-smoke.swift -o "$temp/check"
TMPDIR="$temp" "$temp/check"
