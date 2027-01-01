#!/usr/bin/env bash
# One-off setup, never invoked by a build. No CA, trust override, or
# system-wide installation. Private material only travels through pipes.
set -euo pipefail
umask 077
name="Xinhu Manager Local Code Signing"
kc=$(/usr/bin/security default-keychain -d user | /usr/bin/sed -E 's/^[[:space:]]*"//;s/"$//')
test -f "$kc"
if /usr/bin/security find-certificate -c "$name" "$kc" >/dev/null 2>&1; then
  echo "已存在心狐管理签名证书，未创建新证书。"
  exec /bin/bash "$(dirname "$0")/sign-mac.sh" check
fi
work=$(mktemp -d)
trap 'rm -f "$work/public.crt"; rmdir "$work"' EXIT
# The temporary certificate file is public. The key is created in memory,
# passed to security import on stdin and marked non-extractable (-x).
passphrase=$(/usr/bin/openssl rand -hex 20)
private=$(/usr/bin/openssl req -x509 -newkey rsa:3072 -sha256 -nodes -days 3650 \
  -subj "/CN=$name" -addext 'basicConstraints=critical,CA:FALSE' \
  -addext 'keyUsage=critical,digitalSignature' -addext 'extendedKeyUsage=critical,codeSigning' \
  -keyout /dev/stdout -out "$work/public.crt")
printf '%s\n' "$private" |
  /usr/bin/openssl pkcs12 -export -inkey /dev/stdin -in "$work/public.crt" -name "$name" -descert -passout "pass:$passphrase" |
  /usr/bin/security import /dev/stdin -k "$kc" -f pkcs12 -P "$passphrase" -x -T /usr/bin/codesign
unset private passphrase
/bin/bash "$(dirname "$0")/sign-mac.sh" check
