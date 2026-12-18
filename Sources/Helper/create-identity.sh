#!/bin/bash
# Run once per signing machine. Private key never goes into the project.
set -euo pipefail
name='MacPower Local Signing'
chain="$HOME/Library/Keychains/login.keychain-db"
if security find-certificate -c "$name" "$chain" >/dev/null 2>&1; then
  echo "同名证书已存在，请核对后复用。" >&2
  exit 1
fi
# Anonymous pipes keep the unencrypted private key off disk.
umask 077
pass=$(openssl rand -hex 32)
mkdir -p "${SIGN_WORK:?请设置临时签名目录}"
file=$(mktemp "$SIGN_WORK/identity.XXXXXXXX")
trap 'rm "$file"' EXIT
openssl req -x509 -newkey rsa:3072 -nodes -days 3650 -subj "/CN=$name" \
  -addext 'basicConstraints=critical,CA:FALSE' -addext 'keyUsage=critical,digitalSignature' \
  -addext 'extendedKeyUsage=critical,codeSigning' -keyout /dev/stdout -out /dev/stdout 2>/dev/null |
  openssl pkcs12 -export -legacy -name "$name" -passout "pass:$pass" -out "$file"

security import "$file" -f pkcs12 -P "$pass" -x -T "" -k "$chain"
security find-certificate -c "$name" -Z "$chain" | grep '^SHA-1'
