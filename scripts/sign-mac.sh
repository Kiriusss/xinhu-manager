#!/usr/bin/env bash
# Pin both executables to the same user-keychain identity. A missing or
# ambiguous identity must never silently create a new privacy identity.
set -euo pipefail
name='Xinhu Manager Local Code Signing'
kc=$(/usr/bin/security default-keychain -d user | /usr/bin/sed -E 's/^[[:space:]]*"//;s/"$//')
identities=$(/usr/bin/security find-identity -p codesigning "$kc")
fp=$(printf '%s\n' "$identities" | /usr/bin/awk -F '"' -v name="$name" '$2==name && !seen[$1]++ {split($1,a," "); if(!hash[a[2]]++) print a[2]}')
if ! [[ "$fp" =~ ^[A-Fa-f0-9]{40}$ ]]; then
  echo "需要唯一的「$name」代码签名身份。首次在本机使用请运行 bash scripts/setup-local-signing.sh。若曾签过名，请先检查原钥匙串。不会改用临时签名。" >&2
  exit 1
fi
cert=$(/usr/bin/security find-certificate -c "$name" -p "$kc")
actual=$(printf '%s\n' "$cert" | /usr/bin/openssl x509 -noout -fingerprint -sha1 | /usr/bin/cut -d= -f2 | tr -d ':')
[[ "$fp" = "$actual" ]] || { echo "心狐管理签名证书不唯一。" >&2; exit 1; }
printf '%s\n' "$cert" | /usr/bin/openssl x509 -noout -checkend 0 >/dev/null
case "${1:-}" in
  check) printf '%s\n' "$fp"; exit 0 ;;
  app) id='local.kirius.xinhu-manager' ;;
  helper) id='local.kirius.xinhu-manager.clipboard' ;;
  *) echo 'Usage: sign-mac.sh check | app PATH | helper PATH' >&2; exit 2 ;;
esac
test "$#" = 2
requirement="identifier \"$id\" and certificate leaf = H\"$fp\""
/usr/bin/codesign --force --sign "$fp" --keychain "$kc" --timestamp=none --identifier "$id" \
  --requirements "=designated => $requirement" "$2"
/usr/bin/codesign --verify --strict -R="$requirement" "$2"
