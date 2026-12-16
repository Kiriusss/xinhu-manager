#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
umask 022
version="$(plutil -extract CFBundleShortVersionString raw -o - Info.plist)"
[[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || exit 1
[[ "$(plutil -extract CFBundleIdentifier raw -o - Info.plist)" == org.xinhu.manager.public ]] || exit 1
out="XinhuManager-Public-$version-macOS-arm64.zip"
app="心狐管理公开版.app"
./build.sh
for suite in quick-modules tray codex-repair hardware process center bench cleaner large-files; do
  "./tests/test-$suite.sh"
done
mkdir -p dist
tmp="$(mktemp -d "$PWD/dist/.package.XXXXXX")"
trap 'rm -r "$tmp"' EXIT
ditto -c -k --norsrc --noextattr --keepParent "build-only/$app" "$tmp/$out"
ditto -x -k "$tmp/$out" "$tmp/check"
bundle="$tmp/check/$app"
codesign --verify --deep --strict "$bundle"
cmp Info.plist "$bundle/Contents/Info.plist"
binary="$bundle/Contents/MacOS/XinhuPublic"
cmp "$binary" "build-only/$app/Contents/MacOS/XinhuPublic"
test "$(lipo -archs "$binary")" = arm64
if LC_ALL=C grep -aEq '/Users/[[:alnum:]_.-]+/|/private/var/folders/[a-zA-Z0-9_]+/|/build-only/|/\.local-toolchain/|/usr/local/Cellar/|/opt/homebrew/Cellar/' "$binary"; then
  echo "检测到开发环境绝对路径，取消打包" >&2
  exit 1
fi
(cd "$tmp" && shasum -a 256 "$out" > "$out.sha256")
mv "$tmp/$out" "$tmp/$out.sha256" dist/
(cd dist && shasum -a 256 -c "$out.sha256")
echo "dist/$out"
