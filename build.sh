#!/usr/bin/env bash
set -euo pipefail
umask 022

ROOT="$(cd "$(dirname "$0")" && pwd)"
APP_NAME="心狐管理"
BIN_NAME="XinhuManager"
DEST="/Applications/${APP_NAME}.app"
BUILD_ROOT="${ROOT}/build"
if [[ "$#" == 1 && "$1" == "--build-only" ]]; then
  BUILD_ROOT="${ROOT}/build-only"
elif [[ "$#" != 0 ]]; then
  echo "Usage: $0 [--build-only]" >&2
  exit 2
fi
BUILD="${BUILD_ROOT}/${APP_NAME}.app"
ICON_SRC="${ROOT}/XinhuManager.png"
SWIFT=("$ROOT/ModeRelay.swift" "$ROOT/InputConfig.swift" "$ROOT/Integrations.swift" "$ROOT/Status.swift" "$ROOT/Modules.swift" "$ROOT/App.swift" "$ROOT/Panel.swift" "$ROOT/Engine.swift" "$ROOT/Sensors.swift" "$ROOT/Utilization.swift")
PLIST="${ROOT}/Info.plist"

rm -rf "${BUILD}" "${BUILD_ROOT}/AppIcon.iconset"
mkdir -p "${BUILD}/Contents/MacOS" "${BUILD}/Contents/Resources"

xcrun clang++ -std=c++20 -O2 -target arm64-apple-macos26.0 -c "$ROOT/Hardware.cpp" -o "$BUILD_ROOT/Hardware.o"
xcrun clang++ -std=c++20 -O2 -target arm64-apple-macos26.0 -fobjc-arc -c "$ROOT/Energy.mm" -o "$BUILD_ROOT/Energy.o"
bash "$ROOT/build-input.sh" "$BUILD_ROOT"
xcrun swiftc -whole-module-optimization -import-objc-header "$ROOT/Bridge.h" "$BUILD_ROOT"/{Hardware,Energy}.o "$BUILD_ROOT/libxinhuinput.a" -lc++ -framework Carbon \
  -swift-version 6 -parse-as-library \
  -O \
  -target arm64-apple-macos26.0 \
  -sdk "$(xcrun --show-sdk-path --sdk macosx)" \
  -framework AppKit -framework SwiftUI -framework ServiceManagement -framework IOKit \
  -o "${BUILD}/Contents/MacOS/${BIN_NAME}" \
  "${SWIFT[@]}"

cp "$ROOT/MODULES.md" "$BUILD/Contents/Resources/"
cp "${PLIST}" "${BUILD}/Contents/Info.plist"

if [[ -f "${ICON_SRC}" ]]; then
  ICONSET="${BUILD_ROOT}/AppIcon.iconset"
  mkdir -p "${ICONSET}"
  for size in 16 32 64 128 256 512 1024; do
    sips -z "${size}" "${size}" "${ICON_SRC}" --out "${ICONSET}/icon_${size}x${size}.png" >/dev/null
  done
  sips -z 32 32 "${ICON_SRC}" --out "${ICONSET}/icon_16x16@2x.png" >/dev/null
  sips -z 64 64 "${ICON_SRC}" --out "${ICONSET}/icon_32x32@2x.png" >/dev/null
  sips -z 256 256 "${ICON_SRC}" --out "${ICONSET}/icon_128x128@2x.png" >/dev/null
  sips -z 512 512 "${ICON_SRC}" --out "${ICONSET}/icon_256x256@2x.png" >/dev/null
  sips -z 1024 1024 "${ICON_SRC}" --out "${ICONSET}/icon_512x512@2x.png" >/dev/null
  iconutil -c icns "${ICONSET}" -o "${BUILD}/Contents/Resources/AppIcon.icns"
fi

codesign --force --deep --sign - "${BUILD}" >/dev/null
codesign --verify --deep --strict "${BUILD}"
if [[ "${1:-}" == "--build-only" ]]; then
  echo "Built: ${BUILD}"
  exit 0
fi

if [[ -e "$DEST" ]]; then
  test ! -L "$DEST"
  test "$(plutil -extract CFBundleIdentifier raw "$DEST/Contents/Info.plist")" = local.kirius.xinhu-manager
  if pgrep -x XinhuManager >/dev/null; then
    echo '请先退出心狐管理，再安装新版。推理服务可以保持运行。' >&2
    exit 1
  fi
  PREV="$HOME/.local/share/qwen4-splash/backup/panel-$(date +%Y%m%d%H%M%S).app.saved"
  mkdir -p "$(dirname "$PREV")"
  mv "$DEST" "$PREV"
fi
ditto "$BUILD" "$DEST"
codesign --verify --deep --strict "$DEST"
echo "Installed: $DEST"
