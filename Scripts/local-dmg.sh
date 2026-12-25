#!/bin/bash
# Build a private, native-architecture image with the installed publisher's identity.
set +x
set -euo pipefail
cd "$(dirname "$0")/.."
install=false
case "${1:-}" in
    --install) install=true ;;
    ""|--forget-password) ;;
    *) echo "usage: $0 [--install | --forget-password]" >&2; exit 64 ;;
esac
[[ $# -le 1 && $EUID != 0 ]] || { echo '请以普通用户运行，不要使用 sudo。' >&2; exit 64; }
mkdir -p .build
stage="$(mktemp -d "$PWD/.build/local-dmg.XXXXXXXX")"
pending=
cleanup() {
    if [[ -n "$pending" && -f "$pending" ]]; then
        rm -f "$pending"
        echo '未导入证书。请核对 P12 密码、私钥和已安装正式版的签名后重试。' >&2
    fi
    rm -r "$stage"
}
trap cleanup EXIT
login="$HOME/Library/Keychains/login.keychain-db"
if [[ "${1:-}" == --forget-password || -z "${WAYLINE_LOCAL_P12:-}" ]]; then
    # Opening a specific file keychain requires the deprecated SecKeychainOpen API.
    xcrun swiftc -swift-version 6 -suppress-warnings Scripts/LocalSigningPassword.swift -o "$stage/WaylineSigningPassword"
fi
if [[ "${1:-}" == --forget-password ]]; then
    "$stage/WaylineSigningPassword" "$login" forget || { echo '无法清除密码，请检查登录钥匙串。' >&2; exit 1; }
    echo '登录钥匙串中已无 Wayline 正式签名 P12 密码。'
    exit 0
fi
app=/Applications/Wayline.app
[[ -d "$app" && ! -L "$app" ]] || { echo '请先安装官方 Wayline 到 /Applications。' >&2; exit 1; }
arch=x86_64
if [[ "$(sysctl -in hw.optional.arm64)" == 1 ]]; then arch=arm64; fi
mkdir -p dist/local
# Only the public certificate is extracted. The temporary keychain enforces its pin.
codesign -d --extract-certificates="$stage/cert" "$app" 2>/dev/null
WAYLINE_BUILD_IDENTITY="$(shasum -a 1 < "$stage/cert0" | awk '{print toupper($1)}')"
export WAYLINE_BUILD_IDENTITY
./Scripts/verify-release.sh "$app" "$WAYLINE_BUILD_IDENTITY" "$arch"
info="$app/Contents/Info.plist"
version="$(plutil -extract CFBundleShortVersionString raw "$info")"
build="$(plutil -extract CFBundleVersion raw "$info")"
[[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ && "$build" =~ ^[0-9]+$ ]]
export WAYLINE_LOCAL_VERSION="$version" WAYLINE_LOCAL_BUILD="$build"
export WAYLINE_LOCAL_STAGE="$stage" WAYLINE_LOCAL_STAMP WAYLINE_LOCAL_ORIGINAL
WAYLINE_LOCAL_STAMP="$(date +%Y%m%d-%H%M%S)"
export WAYLINE_LOCAL_BASE="$app"
WAYLINE_LOCAL_ORIGINAL="$(stat -f '%d:%i' "$app")"
# Preserve the signed Helper across toolchain differences only for unchanged inputs.
export WAYLINE_LOCAL_REUSE_HELPER=0
inputs=(Packages/WaylineKit/{Package.swift,Package.resolved,Sources/{WaylineHelper,WaylineProxyService,WaylineNetworkValues,CWaylineTUN}}
        Configuration/local.wayline.helper.plist Scripts/embed-helper.sh)
if ! plutil -extract WaylineLocalHelper raw "$info" >/dev/null 2>&1 &&
   git rev-parse --verify -q "refs/tags/v$version^{commit}" >/dev/null &&
   git diff --quiet "refs/tags/v$version" -- "${inputs[@]}" &&
   untracked="$(git ls-files --others -- "${inputs[@]}")" && [[ -z "$untracked" ]]; then
    export WAYLINE_LOCAL_REUSE_HELPER=1
    echo '复用已验证的正式版 Helper。'
else
    echo '重新编译 Helper。已安装的系统服务如有差异，需先在旧版中准备更新。'
fi
if "$install"; then
    [[ -w /Applications ]] || { echo '当前用户无法写入 /Applications。' >&2; exit 1; }
    xcrun swiftc -swift-version 6 -parse-as-library Wayline/App/{UpdateArchive,UpdateImage,UpdateLaunch}.swift \
        Packages/WaylineKit/Sources/WaylineApplication/SetupRecord.swift \
        Packages/WaylineKit/Sources/WaylineProxyService/{InstalledFile,HelperProtocol,ServiceFiles}.swift \
        Scripts/LocalInstall.swift -o "$stage/install"
fi
official="$HOME/Library/Application Support/WaylineBuild/official"
target="$official/Wayline-Release.p12"
p12="${WAYLINE_LOCAL_P12:-$target}"
if [[ -z "${WAYLINE_LOCAL_P12:-}" && ! -e "$target" && ! -L "$target" ]]; then
    echo '未检测到正式签名证书。'
    while true; do
        echo '1. 选择已有的 .p12 文件    2. 查看迁移说明    3. 退出'
        IFS= read -rp '请选择 [1]：' choice
        case "$choice" in
            1|'')
                p12="$(/usr/bin/osascript -e 'POSIX path of (choose file with prompt "选择原 Wayline 正式签名备份" of type {"p12", "pfx"})')" ||
                    { echo '未选择文件。如无法使用文件窗口，请设置 WAYLINE_LOCAL_P12。' >&2; exit 1; }
                break ;;
            2)
                echo '从旧 Mac 或离线备份安全迁移加密文件，密码请单独保管。'
                echo '旧机路径为 ~/Library/Application Support/WaylineBuild/official/Wayline-Release.p12'
                echo '请勿重新生成证书。详见 docs/distribution.md 的「迁移正式签名证书」。' ;;
            3) exit 0 ;;
            *) echo '请输入 1、2 或 3。' ;;
        esac
    done
    [[ -f "$p12" && -r "$p12" ]] || { echo '无法读取所选备份。' >&2; exit 1; }
    (umask 077; mkdir -p "$official")
    pending="$(mktemp "$official/.import.XXXXXXXX")"
    cat < "$p12" > "$pending"
    p12="$pending"
fi
[[ -s "$p12" && -f "$p12" && -r "$p12" ]] || { echo '无法读取正式签名 P12，请检查文件和 WAYLINE_LOCAL_P12。' >&2; exit 1; }
unset pass encoded
encoded="$(/usr/bin/base64 < "$p12")"
pass=
remember=false
can_remember=false
if [[ -z "${WAYLINE_LOCAL_P12:-}" ]]; then
    if pass="$("$stage/WaylineSigningPassword" "$login" read)"; then
        # Check the same encrypted snapshot we will import. Never retry a failed build.
        if printf '%s' "$encoded" | /usr/bin/base64 -D |
            WAYLINE_SIGNING_PASSWORD="$pass" /usr/bin/openssl pkcs12 -noout -passin env:WAYLINE_SIGNING_PASSWORD 2>/dev/null; then
            echo '已从登录钥匙串读取正式签名密码。'
        else
            echo '已保存的密码无法解锁当前 P12，请重新输入。' >&2
            pass=
            can_remember=true
        fi
    elif [[ $? == 2 ]]; then
        can_remember=true
    else
        echo '无法读取登录钥匙串，请手动输入密码。' >&2
    fi
fi
if [[ -z "$pass" ]]; then
    IFS= read -rsp '正式签名 P12 密码：' pass
    echo
    [[ -n "$pass" ]] || { echo '密码不能为空。' >&2; exit 1; }
    if "$can_remember" && IFS= read -rp '是否将密码记入本机登录钥匙串？[Y/n] ' choice; then
        case "$choice" in ""|y|Y|yes|YES) remember=true ;; esac
    fi
fi
WAYLINE_SIGNING_PASSWORD="$pass" WAYLINE_SIGNING_P12="$encoded" \
    ./Scripts/with-release-keychain.sh /bin/bash -eu -c '
        if [[ -n "$2" ]]; then
            # The keychain has verified this exact snapshot against the installed signer.
            cp /usr/bin/true "$WAYLINE_LOCAL_STAGE/probe"
            codesign --force --timestamp=none --keychain "$WAYLINE_RELEASE_KEYCHAIN" --sign "$WAYLINE_BUILD_IDENTITY" "$WAYLINE_LOCAL_STAGE/probe"
            codesign --verify --strict -R="certificate leaf = H\"$WAYLINE_BUILD_IDENTITY\"" "$WAYLINE_LOCAL_STAGE/probe"
            python3 -I -c "import os, sys; os.link(sys.argv[1], sys.argv[2])" "$2" "$3" 2>/dev/null || { echo "无法保存证书，请检查权限或已有文件。" >&2; exit 1; }
            rm "$2"
            echo "已验证密码、签名身份和私钥，并保存加密 P12。继续构建…"
        fi
        ./Scripts/build.sh --local-release "$1"
        ./Scripts/dmg.sh --local "$1"
    ' local "$arch" "$pending" "$target"
if "$remember"; then
    if printf '%s' "$pass" | "$stage/WaylineSigningPassword" "$login" save; then
        echo '正式签名密码已保存到登录钥匙串。'
    else
        echo '密码未能保存到登录钥匙串，本次打包已完成。' >&2
    fi
fi
unset pass encoded
image="$(cat "$stage/image-path")"
if "$install"; then
    "$stage/install" "$image" "$arch" "$WAYLINE_BUILD_IDENTITY" "$version" "$build" "$WAYLINE_LOCAL_STAMP" "$WAYLINE_LOCAL_ORIGINAL"
fi
