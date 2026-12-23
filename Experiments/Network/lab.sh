#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
umask 077
action="${1:-build}"
case "$action" in build|test) ;; *) exit 2 ;; esac
if (($#)); then shift; fi
developer="$(xcode-select -p)"
args=()
if [[ "$developer" == */CommandLineTools ]]; then
    if [[ "$(swift --version 2>&1)" == *"Swift version 6.4."* ]]; then
        args+=(--build-system native)
    fi
    if [[ "$action" == test ]]; then
        frameworks="$developer/Library/Developer/Frameworks"
        args+=(--disable-xctest -Xswiftc "-F$frameworks" -Xlinker -rpath -Xlinker "$frameworks")
    fi
fi
swift "$action" ${args[@]+"${args[@]}"} "$@"
