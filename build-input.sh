#!/usr/bin/env bash
set -euo pipefail
ROOT="$(cd "$(dirname "$0")" && pwd)"
OUT="$1"

if ! command -v cargo >/dev/null 2>&1; then
  echo "请安装 Rust 和 Cargo，或将 Rust 工具链的 bin 目录加入 PATH。" >&2
  exit 1
fi
export MACOSX_DEPLOYMENT_TARGET=26.0
# Remap source paths so panic locations do not embed a developer's home,
# Cargo cache or checkout path in a distributed executable.
flags=()
if [[ -n "${CARGO_ENCODED_RUSTFLAGS:-}" ]]; then
  IFS=$'\x1f' read -r -a flags <<< "$CARGO_ENCODED_RUSTFLAGS"
elif [[ -n "${RUSTFLAGS:-}" ]]; then
  read -r -a flags <<< "$RUSTFLAGS"
fi
registry="${CARGO_HOME:-$HOME/.cargo}"
flags+=("--remap-path-prefix=$HOME=/home" "--remap-path-prefix=$ROOT=/src" "--remap-path-prefix=$registry=/cargo")
if [[ -d "$registry" ]]; then
  flags+=("--remap-path-prefix=$(cd "$registry" && pwd -P)=/cargo")
fi
export CARGO_ENCODED_RUSTFLAGS="$(IFS=$'\x1f'; echo "${flags[*]}")"
cargo build --manifest-path "$ROOT/input-config/Cargo.toml" --locked \
  --release --target-dir "$OUT/input-config"
cp "$OUT/input-config/release/libxinhuinput.a" "$OUT/libxinhuinput.a"
