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
SWIFT=("$ROOT/PadControls.swift" "$ROOT/OPD.swift" "$ROOT/DesktopProcesses.swift" "$ROOT/ManagerWindow.swift" "$ROOT/UtilitiesPage.swift" "$ROOT/CodexRepair.swift" "$ROOT/CodexDoctor.swift" "$ROOT/Telemetry.swift" "$ROOT/MonitorPages.swift" "$ROOT/TestLab.swift" "$ROOT/TestPages.swift" "$ROOT/HardwareProfile.swift" "$ROOT/ExtraSensors.swift" "$ROOT/BenchEngine.swift" "$ROOT/CleanerEngine.swift" "$ROOT/CleanerPage.swift" "$ROOT/LargeFileScan.swift" "$ROOT/LargeFilePage.swift" "$ROOT/ProcessMeter.swift" "$ROOT/NetworkMeter.swift" "$ROOT/Processes.swift" "$ROOT/FoxStyle.swift" "$ROOT/QuickModules.swift" "$ROOT/QuickLayout.swift" "$ROOT/TrayVisibility.swift" "$ROOT/TrayRefresh.swift" "$ROOT/VergeControl.swift" "$ROOT/VergeSystemProxy.swift" "$ROOT/RequestLog.swift" "$ROOT/CCUsage.swift" "$ROOT/UsagePanel.swift" "$ROOT/VergeStatus.swift" "$ROOT/Status.swift" "$ROOT/App.swift" "$ROOT/Panel.swift" "$ROOT/Sensors.swift" "$ROOT/Utilization.swift")
PLIST="${ROOT}/Info.plist"
SDK="$(xcrun --sdk macosx --show-sdk-path)"
# CLT 27 ships SwiftUI 27 interfaces without the State macro plugin.
if ! xcrun --find actool >/dev/null 2>&1 && xcrun --sdk macosx26.5 --show-sdk-path >/dev/null 2>&1; then
  SDK="$(xcrun --sdk macosx26.5 --show-sdk-path)"
fi

rm -rf "${BUILD}" "${BUILD_ROOT}/AppIcon.icon"
mkdir -p "${BUILD}/Contents/MacOS" "${BUILD}/Contents/Resources"

xcrun clang++ -std=c++20 -O2 -target arm64-apple-macos26.0 -c "$ROOT/ProcessMeter.cpp" -o "$BUILD_ROOT/ProcessMeter.o"
xcrun clang++ -std=c++20 -O2 -target arm64-apple-macos26.0 -c "$ROOT/Hardware.cpp" -o "$BUILD_ROOT/Hardware.o"
xcrun clang++ -std=c++20 -O2 -target arm64-apple-macos26.0 -fobjc-arc -c "$ROOT/Energy.mm" -o "$BUILD_ROOT/Energy.o"
xcrun clang++ -std=c++20 -O2 -target arm64-apple-macos26.0 -fobjc-arc -c "$ROOT/BenchCore.mm" -o "$BUILD_ROOT/BenchCore.o"
source "$ROOT/build-variant.sh"
if [[ "$XINHU_TABLET" != 1 ]]; then
  bash "$ROOT/build-input.sh" "$BUILD_ROOT"
  SWIFT+=("$ROOT/ModeRelay.swift" "$ROOT/InputConfig.swift" "$ROOT/Integrations.swift" "$ROOT/Modules.swift" "$ROOT/Engine.swift")
fi
xcrun swiftc -whole-module-optimization -import-objc-header "$ROOT/Bridge.h" "$BUILD_ROOT"/{Hardware,Energy,ProcessMeter,BenchCore}.o "${VARIANT_ARGS[@]}" -lc++ -lsqlite3 -framework Carbon \
  -swift-version 6 -parse-as-library \
  -O \
  -target arm64-apple-macos26.0 \
  -sdk "$SDK" \
  -framework Metal -framework SystemConfiguration -framework CoreGraphics -framework AppKit -framework SwiftUI -framework ServiceManagement -framework IOKit \
  -o "${BUILD}/Contents/MacOS/${BIN_NAME}" \
  "${SWIFT[@]}"

if [[ "$XINHU_TABLET" != 1 ]]; then
  cp "$ROOT/MODULES.md" "$BUILD/Contents/Resources/"
fi
cp "$ROOT/Vendor/OPD2515/LICENSE" "$BUILD/Contents/Resources/OPD2515-LICENSE.txt"
cp "${PLIST}" "${BUILD}/Contents/Info.plist"

# Keep the original transparent mark for the panel. The native app icon
# compiler creates the rounded background and system appearance variants.
RES="${BUILD}/Contents/Resources"
ICON_DIR="${BUILD_ROOT}/AppIcon.icon"
mkdir -p "$ICON_DIR/Assets"
cp "$ROOT/AppIcon.json" "$ICON_DIR/icon.json"
cp "$ICON_SRC" "$ICON_DIR/Assets/XinhuManager.png"
if [[ "${XINHU_CLASSIC_ICON:-0}" != 1 ]] && xcrun --find actool >/dev/null 2>&1; then
  xcrun actool "$ICON_DIR" --compile "$RES" --platform macosx --target-device mac \
    --minimum-deployment-target 26.0 --app-icon AppIcon --output-format human-readable-text \
    --output-partial-info-plist "$BUILD_ROOT/AppIcon-info.plist" --warnings --notices
  test -s "$RES/Assets.car"
else
  # CLT and headless macOS 15 runners use the same artwork as a classic icon.
  SET="$BUILD_ROOT/AppIcon.iconset"
  mkdir -p "$SET"
  for size in 16 32 128 256 512; do
    sips -z "$size" "$size" "$ICON_SRC" --out "$SET/icon_${size}x${size}.png" >/dev/null
    sips -z "$((size * 2))" "$((size * 2))" "$ICON_SRC" --out "$SET/icon_${size}x${size}@2x.png" >/dev/null
  done
  iconutil --convert icns "$SET" -o "$RES/AppIcon.icns"
  plutil -remove CFBundleIconName "$BUILD/Contents/Info.plist"
fi
test -s "$RES/AppIcon.icns"
sips -Z 126 "$ICON_SRC" --out "$RES/PanelFox.png" >/dev/null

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
    echo '请先退出心狐管理，再安装新版。' >&2
    exit 1
  fi
  PREV="$HOME/Library/Application Support/XinhuManager/Backups/panel-$(date +%Y%m%d%H%M%S).app.saved"
  mkdir -p "$(dirname "$PREV")"
  mv "$DEST" "$PREV"
fi
ditto "$BUILD" "$DEST"
codesign --verify --deep --strict "$DEST"
echo "Installed: $DEST"
