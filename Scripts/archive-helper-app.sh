#!/bin/bash
# Retire only signed, inactive Wayline development installations.
set -euo pipefail
export PATH=/usr/bin:/bin:/usr/sbin:/sbin
cd "$(dirname "$0")/.."
umask 077
case "${1:-}" in
    --development) source=/Library/Wayline ;;
    *) echo 'usage: Scripts/archive-helper-app.sh --development' >&2; exit 64 ;;
esac
[[ "$EUID" -ge 501 ]] || exit 1
leaf="$(python3 -I Scripts/signing.py)"
mkdir -p .build/installation-backups
out=$(mktemp -d "$PWD/.build/installation-backups/Wayline-$(date +%Y%m%d-%H%M%S).XXXXXXXX")
# All privileged work uses fixed system locations. No user-supplied output path.
system_archive() {
sudo /bin/bash -s -- "$source" "$leaf" "$EUID" "$1" <<'ROOT'
set -euo pipefail
export PATH=/usr/bin:/bin:/usr/sbin:/sbin
umask 077
base=$1
[[ "$base" == /Library/Wayline ]] || exit 1
if launchctl print system/local.wayline.helper >/dev/null 2>&1 || pgrep -x WaylineHelper >/dev/null || pgrep -x Wayline >/dev/null; then
    echo '请先恢复网络、注销服务并退出 Wayline。' >&2
    exit 1
fi
for dir in /Library "$base"; do
    [[ -d "$dir" && ! -L "$dir" && "$(stat -f %u "$dir")" == 0 && -z "$(find "$dir" -maxdepth 0 \( -perm -020 -o -perm -002 \) -print)" ]] || exit 1
done
cd "$base" || exit 1
[[ -f owner && ! -L owner && "$(cat owner)" == "$3" ]] || exit 1
[[ ! -L Recovery && ! -e Recovery/recovery.plist && ! -L Recovery/recovery.plist ]] || exit 1
if [[ -e Recovery ]]; then
    [[ -d Recovery && -z "$(find Recovery -mindepth 1 ! -name transaction.lock -print -quit)" ]] || exit 1
    if [[ -e Recovery/transaction.lock ]]; then
        [[ -f Recovery/transaction.lock && ! -L Recovery/transaction.lock && ! -s Recovery/transaction.lock ]] || exit 1
    fi
fi
apps=(Wayline.app)
shopt -s nullglob dotglob
for item in *; do
    case "$item" in
        Wayline.app|owner|Recovery) ;;
        *) exit 1 ;;
    esac
done
for app in "${apps[@]}"; do
    [[ -d "$app" && ! -L "$app" ]] || exit 1
    [[ -z "$(find "$app" \( ! -user root -o -perm -020 -o -perm -002 -o \( ! -type d ! -type f \) \) -print -quit)" ]] || exit 1
    codesign --verify --deep --strict --all-architectures -R="identifier \"local.wayline.app\" and certificate leaf = H\"$2\"" "$app" || exit 1
done
# Exclude owner, recovery data and every file outside the signed bundles.
if [[ "$4" == export ]]; then
    exec /usr/bin/zip -qX1r - "${apps[@]}"
fi
# Recheck the exact exported contents before deleting anything.
[[ "$4" =~ ^[0-9a-f]{64}$ ]] || exit 1
[[ "$(/usr/bin/zip -qX1r - "${apps[@]}" | shasum -a 256 | cut -d' ' -f1)" == "$4" ]] || exit 1
for app in "${apps[@]}"; do rm -r "$app"; done
unlink owner
if [[ -f Recovery/transaction.lock ]]; then unlink Recovery/transaction.lock; fi
if [[ -d Recovery ]]; then rmdir Recovery; fi
cd /Library || exit 1
rmdir "$base"
ROOT
}
system_archive export | cat > "$out/Wayline.zip" || exit 1
cd "$out" || exit 1
shasum -a 256 Wayline.zip > Wayline.zip.sha256
unzip -tq Wayline.zip || exit 1
verify=$(mktemp -d "$out/verify.XXXXXXXX")
trap 'rm -r "$verify"' EXIT
unzip -q Wayline.zip -d "$verify" || exit 1
for app in "$verify"/*.app; do
    codesign --verify --strict --deep --all-architectures -R="identifier \"local.wayline.app\" and certificate leaf = H\"$leaf\"" "$app" || exit 1
done
shasum -a 256 -c Wayline.zip.sha256 || exit 1
system_archive "$(cut -d' ' -f1 Wayline.zip.sha256)" || exit 1
echo "$out/Wayline.zip"
