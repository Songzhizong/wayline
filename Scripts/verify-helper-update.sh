#!/bin/bash
# Compare a verified release candidate with a publisher-signed baseline DMG.
set -euo pipefail
export LC_ALL=C
prior="$1" app="$2" leaf="$3" arch="$4"
[[ "$leaf" =~ ^[[:xdigit:]]{40}$ && ( "$arch" == arm64 || "$arch" == x86_64 ) ]]
work="$(mktemp -d)"
mounted=false
cleanup() {
    if "$mounted"; then hdiutil detach -quiet "$work/mount" || return; fi
    rm -r "$work"
}
trap cleanup EXIT
# A private copy avoids detaching a volume opened by the user.
cp -c "$prior" "$work/base.dmg" || cp "$prior" "$work/base.dmg"
codesign --verify --strict -R="identifier \"local.wayline.image\" and certificate leaf = H\"$leaf\"" "$work/base.dmg"
mkdir "$work/mount"
hdiutil attach -quiet -readonly -nobrowse -noautoopen -mountpoint "$work/mount" "$work/base.dmg"
mounted=true
old="$work/mount/Wayline.app"
fingerprint() {
    local binary="$1/Contents/Helpers/WaylineHelper" info hash
    [[ "$(lipo -archs "$binary")" == "$arch" ]] || return 1
    codesign --verify --strict -R="identifier \"local.wayline.helper\" and certificate leaf = H\"$leaf\"" "$binary" || return 1
    info="$(codesign -dvvv "$binary" 2>&1)" || return 1
    hash="$(awk -F= '$1 == "CDHash" {print $2}' <<< "$info")"
    [[ "$hash" =~ ^[[:xdigit:]]{40}$ ]] || return 1
    echo "$hash"
}
before="$(fingerprint "$old")"
after="$(fingerprint "$app")"
plist=Contents/Resources/local.wayline.helper.plist
# Missing or unreadable files are verification failures, even for intentional changes.
old_config="$(shasum -a 256 < "$old/$plist")"
new_config="$(shasum -a 256 < "$app/$plist")"
result="可沿用已有授权"
changed=false
if [[ "$before" != "$after" || "$old_config" != "$new_config" ]]; then
    changes=()
    if [[ "$before" != "$after" ]]; then changes+=("Helper 签名代码"); fi
    if [[ "$old_config" != "$new_config" ]]; then changes+=("launchd 配置"); fi
    result="${changes[*]}已变，使用系统代理的用户升级时需要重新授权"
    changed=true
fi
summary="$arch · $(basename "$prior") · $result (CDHash $before → $after)"
echo "$summary"
if [[ -n "${GITHUB_STEP_SUMMARY:-}" ]]; then echo "- $summary" >> "$GITHUB_STEP_SUMMARY"; fi
if "$changed" && [[ "${WAYLINE_ALLOW_HELPER_CHANGE:-false}" != true ]]; then
    echo '发现未预期的服务变化。请核对差异后再打包。' >&2
    exit 3
fi
