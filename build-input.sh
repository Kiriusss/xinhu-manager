#!/usr/bin/env bash
set -euo pipefail
ROOT="$(cd "$(dirname "$0")" && pwd)"
OUT="$1"

# A workstation may keep an offline Rust toolchain outside PATH.
local_tools="$ROOT/.local-toolchain"
if ! command -v cargo >/dev/null 2>&1 && [[ -x "$local_tools/bin/cargo" ]]; then
  export PATH="$local_tools/bin:$PATH"
  if [[ -d "$local_tools/cargo-home" ]]; then
    export CARGO_HOME="$local_tools/cargo-home" CARGO_NET_OFFLINE=true
  fi
fi
if ! command -v cargo >/dev/null 2>&1; then
  echo "请安装 Rust 和 Cargo，或将 Rust 工具链的 bin 目录加入 PATH。" >&2
  exit 1
fi
export MACOSX_DEPLOYMENT_TARGET=26.0
cargo build --manifest-path "$ROOT/input-config/Cargo.toml" --locked \
  --release --target-dir "$OUT/input-config"
cp "$OUT/input-config/release/libxinhuinput.a" "$OUT/libxinhuinput.a"
