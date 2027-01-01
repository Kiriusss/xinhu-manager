#!/bin/bash
set -euo pipefail
umask 077
cd "$(dirname "$0")/.."
temp="$(mktemp -d)"
trap 'rm -rf "$temp"' EXIT
ulimit -c 0
xcrun swiftc -swift-version 6 -parse-as-library -target arm64-apple-macos26.0 \
    ClipboardBoard.swift tests/ClipboardBoardTests.swift -o "$temp/clipboard-board"
"$temp/clipboard-board"
xcrun swiftc -swift-version 6 -parse-as-library -target arm64-apple-macos26.0 \
    ClipboardBoard.swift ClipboardSync.swift Interconnect.swift InterconnectInput.swift InterconnectAudio.swift InterconnectSender.swift -framework Carbon tests/ClipboardSyncTests.swift -o "$temp/clipboard-sync"
"$temp/clipboard-sync" --test
xcrun swiftc -swift-version 6 -parse-as-library -target arm64-apple-macos26.0 \
    Interconnect.swift InterconnectInput.swift InterconnectAudio.swift InterconnectSender.swift \
    -framework Carbon tests/InterconnectTests.swift -o "$temp/interconnect"
"$temp/interconnect"
