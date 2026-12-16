#!/usr/bin/env bash
set -euo pipefail
umask 022

ROOT="$(cd "$(dirname "$0")" && pwd)"
PLIST="$ROOT/Info.plist"
APP_NAME="$(plutil -extract CFBundleName raw -o - "$PLIST")"
BIN_NAME="$(plutil -extract CFBundleExecutable raw -o - "$PLIST")"
test "$APP_NAME" = "心狐管理公开版" && test "$BIN_NAME" = "XinhuPublic" || exit 1
BUILD_ROOT="$ROOT/build-only"
if [[ "$#" -gt 1 || ( "$#" -eq 1 && "$1" != --build-only ) ]]; then
  echo "Usage: $0 [--build-only]" >&2
  exit 2
fi
BUILD="$BUILD_ROOT/$APP_NAME.app"
ICON_SRC="$ROOT/XinhuManager.png"
SWIFT=("$ROOT"/*.swift)

rm -rf "${BUILD}" "${BUILD_ROOT}/AppIcon.icon"
mkdir -p "${BUILD}/Contents/MacOS" "${BUILD}/Contents/Resources"

xcrun clang++ -ffile-prefix-map="$ROOT"=/src -std=c++20 -O2 -target arm64-apple-macos26.0 -c "$ROOT/ProcessMeter.cpp" -o "$BUILD_ROOT/ProcessMeter.o"
xcrun clang++ -ffile-prefix-map="$ROOT"=/src -std=c++20 -O2 -target arm64-apple-macos26.0 -c "$ROOT/Hardware.cpp" -o "$BUILD_ROOT/Hardware.o"
xcrun clang++ -ffile-prefix-map="$ROOT"=/src -std=c++20 -O2 -target arm64-apple-macos26.0 -fobjc-arc -c "$ROOT/Energy.mm" -o "$BUILD_ROOT/Energy.o"
xcrun clang++ -ffile-prefix-map="$ROOT"=/src -std=c++20 -O2 -target arm64-apple-macos26.0 -fobjc-arc -c "$ROOT/BenchCore.mm" -o "$BUILD_ROOT/BenchCore.o"
bash "$ROOT/build-input.sh" "$BUILD_ROOT"
xcrun swiftc -whole-module-optimization -import-objc-header "$ROOT/Bridge.h" "$BUILD_ROOT"/{Hardware,Energy,ProcessMeter,BenchCore}.o "$BUILD_ROOT/libxinhuinput.a" -lc++ -lsqlite3 -file-prefix-map "$ROOT=/src" -debug-prefix-map "$ROOT=/src" \
  -swift-version 6 -parse-as-library \
  -O -Xlinker -no_adhoc_codesign \
  -target arm64-apple-macos26.0 \
  -sdk "$(xcrun --show-sdk-path --sdk macosx)" \
  -framework Metal -framework SystemConfiguration -framework CoreGraphics -framework AppKit -framework SwiftUI -framework ServiceManagement -framework IOKit \
  -o "${BUILD}/Contents/MacOS/${BIN_NAME}" \
  "${SWIFT[@]}"

# Drop linker debug references to the build directory before signing.
xcrun strip -S "$BUILD/Contents/MacOS/$BIN_NAME"
cp "${PLIST}" "${BUILD}/Contents/Info.plist"

# Keep the original transparent mark for the panel. The native app icon
# compiler creates the rounded background and system appearance variants.
RES="${BUILD}/Contents/Resources"
ICON_DIR="${BUILD_ROOT}/AppIcon.icon"
mkdir -p "$ICON_DIR/Assets"
cp "$ROOT/AppIcon.json" "$ICON_DIR/icon.json"
cp "$ICON_SRC" "$ICON_DIR/Assets/XinhuManager.png"
xcrun actool "$ICON_DIR" --compile "$RES" --platform macosx --target-device mac \
  --minimum-deployment-target 26.0 --app-icon AppIcon --output-format human-readable-text \
  --output-partial-info-plist "$BUILD_ROOT/AppIcon-info.plist" --warnings --notices
test -s "$RES/AppIcon.icns" && test -s "$RES/Assets.car" || exit 1
sips -Z 126 "$ICON_SRC" --out "$RES/PanelFox.png" >/dev/null

codesign --force --deep --sign - "${BUILD}" >/dev/null
codesign --verify --deep --strict "${BUILD}"
echo "Built: $BUILD"
