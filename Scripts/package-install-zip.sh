#!/bin/bash
# Package the verified release app and guide for Finder's Archive Utility.
set -euo pipefail
[[ $# == 5 ]] || { echo 'usage: package-install-zip.sh app guide output.zip fingerprint arch' >&2; exit 64; }
app=$1 guide=$2 output=$3 leaf=$4 arch=$5
work=$(mktemp -d)
trap 'rm -r "$work"' EXIT
mkdir "$work/contents"
ditto "$app" "$work/contents/Wayline.app"
cp "$guide" "$work/contents/安装说明.txt"
ditto -c -k "$work/contents" "$work/install.zip"
ditto -x -k "$work/install.zip" "$work/check"
cmp "$guide" "$work/check/安装说明.txt"
cmp "$app/Contents/Info.plist" "$work/check/Wayline.app/Contents/Info.plist"
"$(dirname "$0")/verify-release.sh" "$work/check/Wayline.app" "$leaf" "$arch"
mv "$work/install.zip" "$output"
