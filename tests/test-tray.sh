#!/bin/bash
set -euo pipefail
umask 077
cd "$(dirname "$0")/.."
tmp="$(mktemp -d /private/tmp/xinhu-tray.XXXXXXXX)"
trap 'rm -rf "$tmp"' EXIT
ulimit -c 0
xcrun swiftc -swift-version 6 -parse-as-library -target arm64-apple-macos26.0 \
  -D TRAY_TESTING TrayVisibility.swift TrayRefresh.swift tests/tray-smoke.swift -o "$tmp/check"
"$tmp/check" "$tmp"
