#!/bin/bash
# Run inside the extracted release, before moving the app to Applications.
set -euo pipefail
cd "$(dirname "$0")"
app=MacPower.app
helper="$app/Contents/Helpers/MacPowerHelper"
name="MacPower Local Signing"
chain="$HOME/Library/Keychains/login.keychain-db"
fail() { echo "$1" >&2; exit 1; }

[[ $EUID != 0 ]] || fail '请用自己的账号签名，不要使用 sudo。'
[[ -d "$app" && ! -L "$app" && -f "$helper" ]] || fail '请在解压后的完整发布目录内运行。'
[[ -z "$(/usr/bin/find "$app" -type l -print)" ]] || fail '应用包包含意外链接，已停止。'
/usr/bin/codesign --verify --deep --strict -R='identifier "local.macpower.limiter"' "$app"
/usr/bin/codesign --verify --strict -R='identifier "local.macpower.limiter.helper"' "$helper"

if ! /usr/bin/security find-certificate -c "$name" "$chain" >/dev/null 2>&1; then
  if [[ -x /opt/homebrew/opt/openssl@3/bin/openssl ]]; then
    export PATH="/opt/homebrew/opt/openssl@3/bin:$PATH"
  fi
  case "$(openssl version)" in
    "OpenSSL 3."*|"OpenSSL 4."*) ;;
    *) fail '首次签名需要 OpenSSL 3。使用 Homebrew 可执行 brew install openssl@3 后重试。' ;;
  esac
  work=$(/usr/bin/mktemp -d ./signing.XXXXXXXX)
  trap '/bin/rmdir "$work"' EXIT
  SIGN_WORK="$work" /bin/bash ./create-identity.sh
fi
identity=$(/usr/bin/security find-certificate -a -c "$name" -Z "$chain" |
  /usr/bin/awk '/^SHA-1 hash:/ {print $3}')
[[ "$identity" =~ ^[0-9A-Fa-f]{40}$ ]] || fail '未找到唯一的签名证书，请在钥匙串中检查同名证书。'

/usr/bin/codesign --force --options runtime --timestamp=none --sign "$identity" \
  --identifier local.macpower.limiter.helper "$helper"
/usr/bin/codesign --force --options runtime --timestamp=none --sign "$identity" "$app"
for file in "$helper" "$app"; do
  /usr/bin/codesign --verify --deep --strict -R="certificate leaf = H\"$identity\"" "$file"
done
echo '本机签名验证通过。请将 MacPower.app 移入「应用程序」后再打开。'
