#!/usr/bin/env bash
# Verify macOS can recognize two different builds using the first build's DR.
set -euo pipefail
cd "$(dirname "$0")/.."
source_app="${1:-build-only/心狐管理.app}"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
app="$tmp/心狐管理.app"
ditto "$source_app" "$app"
helper="/Contents/Helpers/XinhuClipboard"
fp=$(bash scripts/sign-mac.sh check)
require() { /usr/bin/codesign -d -r- "$1" 2>&1 | sed -n 's/^designated => //p'; }
signHash() { /usr/bin/codesign -d -vvvv "$1" 2>&1 | sed -n 's/^CDHash=//p'; }
first=$(require "$source_app")
tool=$(require "$source_app$helper")
test -n "$first" && test -n "$tool"
plutil -replace CFBundleVersion -string 987654 "$app/Contents/Info.plist"
bash scripts/sign-mac.sh helper "$app$helper"
bash scripts/sign-mac.sh app "$app"
for variant in "$source_app" "$app"; do
    /usr/bin/codesign --verify --deep --strict -R="$first" "$variant"
    /usr/bin/codesign --verify --strict -R="$tool" "$variant$helper"
    /usr/bin/codesign --verify --strict -R="identifier \"local.kirius.xinhu-manager\" and certificate leaf = H\"$fp\"" "$variant"
    /usr/bin/codesign --verify --strict -R="identifier \"local.kirius.xinhu-manager.clipboard\" and certificate leaf = H\"$fp\"" "$variant$helper"
done
test "$(require "$app")" = "$first"
test "$(require "$app$helper")" = "$tool"
test "$(signHash "$source_app")" != "$(signHash "$app")"
if /usr/bin/codesign --verify --strict -R="$first" "$app$helper" 2>/dev/null; then
    echo 'Unexpected match between app and helper' >&2
    exit 1
fi
echo "PASS independent app and helper identities, stable across builds"
echo "CDHash $(signHash "$source_app") -> $(signHash "$app")"
echo "$first"
