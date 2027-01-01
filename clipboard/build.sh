#!/usr/bin/env bash
set -euo pipefail
ROOT="$(cd "$(dirname "$0")" && pwd)"
if [[ $# != 2 || ( $1 != mac && $1 != windows && $1 != installer ) ]]; then
  echo "Usage: clipboard/build.sh mac|windows|installer OUTPUT_DIRECTORY" >&2
  exit 2
fi
mkdir -p "$2"
out="$(cd "$2" && pwd)"
cd "$ROOT"
if ! command -v go >/dev/null && [[ -x ../.local-toolchain/go/bin/go ]]; then
  export PATH="$ROOT/../.local-toolchain/go/bin:$PATH"
fi
if ! command -v go >/dev/null; then
  echo '请将 Go 1.24 或更高版本加入 PATH，或放在仓库的 .local-toolchain/go 目录。' >&2
  exit 1
fi
export CGO_ENABLED=0 GOTOOLCHAIN=local GOPROXY=off
if [[ $1 == mac ]]; then
  GOOS=darwin GOARCH=arm64 go build -trimpath -buildvcs=false -ldflags='-s -w' -o "$out/XinhuClipboard" ./cmd/mac
  bash "$ROOT/../scripts/sign-mac.sh" helper "$out/XinhuClipboard"
elif [[ $1 == installer ]]; then
  for tool in python3 wixl msibuild msiinfo msiextract; do
    command -v "$tool" >/dev/null || { echo "Missing build tool: $tool" >&2; exit 1; }
  done
  stage="$(mktemp -d)"
  trap 'rm -rf "$stage"' EXIT
  bash "$ROOT/build.sh" windows "$stage"
  go run ./cmd/icon -ico "$stage/Xinhu.ico"
  cp "$(go env GOROOT)/LICENSE" "$stage/Go-LICENSE.txt"
  python3 -B installer/package.py "$stage" "$out"
else
  go run ./cmd/icon
  for target in amd64 arm64; do
    name="$target"
    [[ "$target" != amd64 ]] || name=x64
    GOOS=windows GOARCH="$target" go build -trimpath -buildvcs=false -ldflags='-s -w -H=windowsgui' \
      -o "$out/XinhuClipboard-$name.exe" ./cmd/windows
  done
fi
