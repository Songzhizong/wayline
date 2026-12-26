#!/bin/bash
# Inspect or retire the stopped Build 11+ production LaunchDaemon.
set -euo pipefail
export PATH=/usr/bin:/bin:/usr/sbin:/sbin LC_ALL=C
root=/Library/Wayline
helper="$root/WaylineHelper"
core="$root/WaylineCore"
plist=/Library/LaunchDaemons/local.wayline.helper.plist
label=system/local.wayline.helper
app=/Applications/Wayline.app
die() { echo "$*" >&2; exit 1; }
absent() { [[ ! -e "$1" && ! -L "$1" ]]; }
if [[ $# == 0 || ( $# == 1 && "$1" == --remove ) ]]; then
    [[ $EUID != 0 ]] || die '请先以普通登录用户核对签名和构建记录。'
    codesign --verify --strict --all-architectures -R='identifier "local.wayline.helper" and certificate leaf[subject.CN] exists' "$helper"
    tmp=$(mktemp -d)
    trap 'rm -r "$tmp"' EXIT
    codesign -d --extract-certificates="$tmp/cert" "$helper" 2>/dev/null
    pin=$(shasum -a 1 < "$tmp/cert0" | awk '{ print toupper($1) }')
    echo "已安装的旧服务证书指纹：$pin"
    for record in release-identity identity; do
        if [[ -f "$HOME/Library/Application Support/WaylineBuild/$record" ]] &&
            [[ "$(cat "$HOME/Library/Application Support/WaylineBuild/$record")" == "$pin" ]]; then
            echo "指纹与当前用户的本机构建记录 $record 相符。"
            if [[ $# == 1 ]]; then
                exec sudo /bin/bash "$0" --remove "$pin"
            fi
            exit 0
        fi
    done
    echo "本机未找到匹配的构建记录；可向原构建者核对这个公开指纹。"
    [[ $# == 0 ]] || exit 1
    exit 0
fi
[[ $# == 2 && "$1" == --remove && "$2" =~ ^[[:xdigit:]]{40}$ ]] ||
    die '用法：bash retired-service.sh 或 sudo bash retired-service.sh --remove 已核实的旧证书指纹'
[[ $EUID == 0 && ${SUDO_UID:-} =~ ^[0-9]+$ && $SUDO_UID -ge 501 &&
   "$SUDO_UID" == "$(stat -f %u /dev/console)" ]] || die '请由当前登录用户使用 sudo 确认移除。'
stopped() {
    local job=0 proc=0
    launchctl print "$label" >/dev/null 2>&1 || job=$?
    pgrep -U 0 -x WaylineHelper >/dev/null 2>&1 || proc=$?
    absent /private/var/run/local.wayline.tun.release/session || die 'TUN 恢复记录仍在，请完成恢复后重试。'
    absent /private/var/run/local.wayline.helper.core || die '托管内核尚未确认退出，请先完成恢复检查。'
    [[ "$job:$proc" == 113:1 ]] || die '请先恢复网络，在「登录项与扩展」停用旧 WaylineHelper，确认任务及进程均已退出。'
}
protected() {
    [[ ! -L "$1" && "$(stat -f '%u:%Lp' "$1")" == "0:$2" &&
       "$(ls -lde "$1" | wc -l)" -eq 1 ]] || die '文件归属或权限异常，已停止。'
    if [[ "$3" == dir ]]; then [[ -d "$1" ]]; else [[ -f "$1" && "$(stat -f %l "$1")" == 1 ]]; fi ||
        die '文件类型异常，已停止。'
}
stopped
if absent "$root" && absent "$plist"; then echo '系统服务已移除。'; exit 0; fi
for d in /Library /Library/LaunchDaemons "$root"; do protected "$d" 755 dir; done
protected "$helper" 755 file
for f in "$plist" "$root"/{application,installation,owner}; do protected "$f" 644 file; done
[[ "$(cat "$root/application")" == "$app" && "$(cat "$root/owner")" == "$SUDO_UID" &&
   "$(cat "$root/installation")" =~ ^[[:xdigit:]]{8}(-[[:xdigit:]]{4}){3}-[[:xdigit:]]{12}$ ]] ||
    die '服务属于其他安装或用户，已停止。'
codesign --verify --strict --all-architectures -R="identifier \"local.wayline.helper\" and certificate leaf = H\"$2\"" "$helper"
if ! absent "$core"; then
    protected "$core" 755 file
    codesign --verify --strict --all-architectures -R="identifier \"local.wayline.core\" and certificate leaf = H\"$2\"" "$core"
fi
# Match the exact launchd configuration shipped with this generation.
[[ "$(shasum -a 256 < "$plist" | awk '{print $1}')" == 751ed2072e954765d002c9a2c0caa84dc15088139c15d49b8db6469373489b1b ]] ||
    die '系统任务清单与此版本不符，已停止。'
shopt -s nullglob dotglob
for f in "$root"/*; do
    case "${f##*/}" in owner|installation|application|WaylineHelper|WaylineCore|WaylineCore.update|Recovery) ;; *) die '安装目录含未识别文件，已停止。';; esac
done
if ! absent "$root/Recovery"; then
    protected "$root/Recovery" 700 dir
    absent "$root/Recovery/recovery.plist" || die '网络恢复记录仍在，请完成恢复后重试。'
    for f in "$root/Recovery"/*; do
        [[ "$f" == "$root/Recovery/transaction.lock" && ! -s "$f" ]] || die '恢复目录含未识别状态，已停止。'
        protected "$f" 600 file
    done
fi
stopped
if [[ -d "$root/Recovery" ]]; then
    if [[ -f "$root/Recovery/transaction.lock" ]]; then unlink "$root/Recovery/transaction.lock"; fi
    rmdir "$root/Recovery"
fi
if ! absent "$core.update"; then unlink "$core.update"; fi
if ! absent "$core"; then unlink "$core"; fi
for f in "$plist" "$helper" "$root"/{installation,application,owner}; do unlink "$f"; done
rmdir "$root"
stopped
echo '旧系统服务已移除，Wayline 应用和个人数据已保留。'
