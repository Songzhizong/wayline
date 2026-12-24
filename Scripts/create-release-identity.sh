#!/bin/bash
# Create an encrypted backup outside the checkout. Never import it into login.
set -euo pipefail
umask 077
cd "$(dirname "$0")/.."
dest="${1:-$HOME/Library/Application Support/WaylineBuild/official}"
mkdir -p "$dest"
dest="$(cd "$dest" && pwd -P)"
case "$dest/" in "$(pwd -P)/"*) echo '请选择仓库外的备份目录。' >&2; exit 1;; esac
out="$dest/Wayline-Release.p12"
[[ ! -e "$out" && ! -L "$out" ]] || { echo '已有发布证书，拒绝覆盖。' >&2; exit 1; }
work="$(mktemp -d "$dest/.new.XXXXXXXX")"
trap 'rm -rf "$work"' EXIT
cat > "$work/sign.cnf" <<'CONFIG'
[req]
prompt = no
distinguished_name = subject
x509_extensions = signing
[subject]
CN = Wayline Release Signing
[signing]
basicConstraints = critical,CA:FALSE
keyUsage = critical,digitalSignature
extendedKeyUsage = critical,codeSigning
CONFIG
read -rsp '输入密码管理器生成的至少 24 位随机英文数字密码并保存好：' password
echo
[[ "$password" =~ ^[a-zA-Z0-9]{24,}$ ]] || { echo '密码至少 24 位，仅限英文字母和数字。' >&2; exit 1; }
read -rsp '再次输入：' confirm
echo
[[ "$password" == "$confirm" ]] || { echo '两次密码不一致。' >&2; exit 1; }
openssl=/usr/bin/openssl
"$openssl" req -newkey rsa:3072 -nodes -x509 -sha256 -days 3650 -config "$work/sign.cnf" \
    -keyout "$work/key" -out "$work/cert"
"$openssl" pkcs12 -export -inkey "$work/key" -in "$work/cert" -out "$work/backup" \
    -keypbe AES-256-CBC -certpbe AES-256-CBC -passout stdin <<< "$password"
"$openssl" pkcs12 -in "$work/backup" -passin stdin -noout <<< "$password"
ln "$work/backup" "$out"
echo "已生成 $out"
"$openssl" x509 -in "$work/cert" -noout -fingerprint -sha1 | tr -d ':'
