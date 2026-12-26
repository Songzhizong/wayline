#!/bin/bash
# Compare a verified release candidate with a publisher-signed baseline DMG.
set -euo pipefail
export LC_ALL=C
prior="$1" app="$2" leaf="$3" arch="$4"
[[ "$leaf" =~ ^[[:xdigit:]]{40}$ && ( "$arch" == arm64 || "$arch" == x86_64 ) ]]
previous="${WAYLINE_PREVIOUS_FINGERPRINT:-$leaf}"
[[ "$previous" =~ ^[A-F0-9]{40}$ ]]
work="$(mktemp -d)"
mounted=false
cleanup() {
    if "$mounted"; then hdiutil detach -quiet "$work/mount" || return; fi
    rm -r "$work"
}
trap cleanup EXIT
# A private copy avoids detaching a volume opened by the user.
cp -c "$prior" "$work/base.dmg" || cp "$prior" "$work/base.dmg"
codesign --verify --strict -R="identifier \"local.wayline.image\" and certificate leaf = H\"$previous\"" "$work/base.dmg"
mkdir "$work/mount"
hdiutil attach -quiet -readonly -nobrowse -noautoopen -mountpoint "$work/mount" "$work/base.dmg"
mounted=true
old="$work/mount/Wayline.app"
fingerprint() {
    local binary="$1/Contents/Helpers/$3" info hash leaf="$2"
    [[ "$(lipo -archs "$binary")" == "$arch" ]] || return 1
    codesign --verify --strict -R="identifier \"local.wayline.$4\" and certificate leaf = H\"$leaf\"" "$binary" || return 1
    info="$(codesign -dvvv "$binary" 2>&1)" || return 1
    hash="$(awk -F= '$1 == "CDHash" {print $2}' <<< "$info")"
    [[ "$hash" =~ ^[[:xdigit:]]{40}$ ]] || return 1
    echo "$hash"
}
before="$(fingerprint "$old" "$previous" WaylineHelper helper)"
after="$(fingerprint "$app" "$leaf" WaylineHelper helper)"
core_before="$(fingerprint "$old" "$previous" WaylineCore core)"
core_after="$(fingerprint "$app" "$leaf" WaylineCore core)"
plist=Contents/Resources/local.wayline.helper.plist
# Missing or unreadable files are verification failures, even for intentional changes.
old_config="$(shasum -a 256 < "$old/$plist")"
new_config="$(shasum -a 256 < "$app/$plist")"
result="可沿用已有授权"
changed=false
if [[ "$previous" != "$leaf" || "$before" != "$after" || "$old_config" != "$new_config" ]]; then
    changes=()
    if [[ "$previous" != "$leaf" ]]; then changes+=("发布证书（需用旧版移除服务并手动安装）"); fi
    if [[ "$before" != "$after" ]]; then changes+=("Helper 签名代码"); fi
    if [[ "$core_before" != "$core_after" ]]; then changes+=("WaylineCore 签名代码"); fi
    if [[ "$old_config" != "$new_config" ]]; then changes+=("launchd 配置"); fi
    result="${changes[*]}已变，使用系统服务的用户升级时需要重新授权"
    changed=true
elif [[ "$core_before" != "$core_after" ]]; then
    result="仅 WaylineCore 签名代码变化，在线升级和本地安装可由现有 Helper 独立更新内核"
fi
summary="$arch · $(basename "$prior") · $result (Helper $before → $after, Core $core_before → $core_after)"
echo "$summary"
if [[ -n "${GITHUB_STEP_SUMMARY:-}" ]]; then echo "- $summary" >> "$GITHUB_STEP_SUMMARY"; fi
if "$changed" && [[ "${WAYLINE_ALLOW_HELPER_CHANGE:-false}" != true ]]; then
    echo '发现未预期的服务变化。请核对差异后再打包。' >&2
    exit 3
fi
