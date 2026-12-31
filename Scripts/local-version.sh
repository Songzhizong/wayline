# Sourced by local-dmg.sh and its isolated packaging test.
local_dmg_version() {
    local tag
    tag="$(git tag --merged HEAD --sort=-version:refname --list 'v*' |
        awk '/^v[0-9]+\.[0-9]+\.[0-9]+$/ && !found { print; found=1 }')" || tag=
    if [[ -n "$tag" ]]; then
        WAYLINE_LOCAL_VERSION="${tag#v}"
        WAYLINE_LOCAL_BUILD="$(git show "refs/tags/$tag:Configuration/CommandLineInfo.plist" |
            plutil -extract CFBundleVersion raw -)"
    else
        echo '未找到当前源码可达的正式版标签，沿用已安装版本。' >&2
        WAYLINE_LOCAL_VERSION="$(plutil -extract CFBundleShortVersionString raw "$1")"
        WAYLINE_LOCAL_BUILD="$(plutil -extract CFBundleVersion raw "$1")"
    fi
    [[ "$WAYLINE_LOCAL_VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ && "$WAYLINE_LOCAL_BUILD" =~ ^[0-9]+$ ]]
    export WAYLINE_LOCAL_VERSION WAYLINE_LOCAL_BUILD
}
