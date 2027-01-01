#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
if [[ "${XH_VISIBLE_FOCUS_TEST:-}" != 1 ]]; then
    echo 'SKIP set XH_VISIBLE_FOCUS_TEST=1 on an unlocked Mac to briefly show the cross-screen panel.'
    exit 0
fi
umask 077
temp="$(mktemp -d)"
trap 'rm -rf "$temp"' EXIT
ulimit -c 0
xcrun swiftc -swift-version 6 -parse-as-library -target arm64-apple-macos26.0 \
    Interconnect.swift InterconnectInput.swift InterconnectAudio.swift InterconnectSender.swift \
    -framework Carbon tests/DeskFocusTests.swift -o "$temp/check"
"$temp/check"
"$temp/check" --regular
