#!/bin/bash
set -euo pipefail
umask 077
cd "$(dirname "$0")/.."
temp="$(mktemp -d)"
trap 'rm -rf "$temp"' EXIT
ulimit -c 0
cargo test --manifest-path input-config/Cargo.toml --locked --target-dir "$temp/rust-tests"
./build-input.sh "$temp"
swift=(xcrun swiftc -swift-version 6 -parse-as-library -target arm64-apple-macos26.0)
"${swift[@]}" CodexDoctor.swift tests/doctor-smoke.swift -o "$temp/doctor"
"$temp/doctor"
"${swift[@]}" -import-objc-header InputConfig.h "$temp/libxinhuinput.a" \
    CodexDoctor.swift CodexRepair.swift tests/codex-repair-smoke.swift -o "$temp/repair"
"$temp/repair"
