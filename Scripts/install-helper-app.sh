#!/bin/bash
# Compatibility entry point. Installation is always an explicit in-app action.
set -euo pipefail
cd "$(dirname "$0")/.."
if [[ "$#" != 1 || "$1" != --install || "$EUID" == 0 ]]; then
    echo "以普通用户构建后打开 .build/Wayline.app，在高级设置中安装开发服务。" >&2
    exit 64
fi
app="$PWD/.build/Wayline.app"
codesign --verify --strict --deep --all-architectures -R='identifier "local.wayline.app.dev"' "$app"
echo "请在「设置 → 高级 → 系统服务」点击「安装并授权」。后续构建无需再次运行此脚本。"
open "$app"
