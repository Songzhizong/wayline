#!/bin/bash
# Read-only. No sudo, no raw database dump on disk or in diagnostics.
set -euo pipefail
export PATH=/usr/bin:/bin:/usr/sbin:/sbin
export LC_ALL=C
if [[ $# != 0 || $EUID == 0 ]]; then
    echo "请使用当前登录用户运行 ./Scripts/check-uninstall.sh" >&2
    exit 64
fi
result=0
for path in /Applications/Wayline.app /Library/Wayline /Library/LaunchDaemons/local.wayline.helper.plist \
    /Library/PrivilegedHelperTools/local.wayline.helper /private/var/run/local.wayline.helper.core; do
    if [[ -e "$path" || -L "$path" ]]; then
        echo "仍存在 $path"
        result=1
    fi
done
job=0
launchctl print system/local.wayline.helper >/dev/null 2>&1 || job=$?
process=0
pgrep -x -U 0 WaylineHelper >/dev/null 2>&1 || process=$?
if [[ $job == 113 && $process == 1 ]]; then
    echo "未发现系统任务或 root WaylineHelper 进程。"
elif [[ $job == 0 || $process == 0 ]]; then
    echo "仍有 Wayline 系统任务或 Helper 进程。"
    result=1
else
    echo "无法确认系统任务或 Helper 进程状态。" >&2
    exit 2
fi
if [[ -d "$HOME/Library/Application Support/Wayline" ]]; then
    echo "当前用户的 Wayline 数据目录仍在，默认卸载会保留。"
fi
echo "检查范围为 Wayline 安装文件、任务与进程。系统管理的后台历史不代表正在运行。"
exit "$result"
