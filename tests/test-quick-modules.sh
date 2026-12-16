#!/bin/bash
set -euo pipefail
umask 077
cd "$(dirname "$0")/.."
temp="$(mktemp -d)"
trap 'rm -rf "$temp"' EXIT
ulimit -c 0
swift=(xcrun swiftc -swift-version 6 -parse-as-library -target arm64-apple-macos26.0)
"${swift[@]}" CCUsage.swift tests/cc-usage-smoke.swift -lsqlite3 -o "$temp/usage"
"$temp/usage" "$@"
TZ=America/Los_Angeles "$temp/usage"
"${swift[@]}" QuickLayout.swift tests/quick-layout-smoke.swift -o "$temp/layout"
"$temp/layout"
"${swift[@]}" VergeStatus.swift tests/verge-status-smoke.swift -o "$temp/verge"
"$temp/verge" "$@"
"${swift[@]}" VergeStatus.swift VergeSystemProxy.swift tests/verge-system-proxy-smoke.swift -o "$temp/proxy"
"$temp/proxy" "$@"
