#!/bin/bash
# Build the check/run host without starting any services.
set -euo pipefail
cd "$(dirname "$0")"
export GOWORK=off GOOS=darwin CGO_ENABLED=1
export MACOSX_DEPLOYMENT_TARGET=15.0
export CGO_CFLAGS="-O2 -g -mmacosx-version-min=15.0"
export CGO_LDFLAGS="-mmacosx-version-min=15.0"
mkdir -p .build
work=$(mktemp -d .build/core.XXXXXXXX)
trap 'rm -r "$work"' EXIT
debug_slice=
if [[ "${1:-}" == --debug ]]; then
    [[ $# == 2 && ( "$2" == arm64 || "$2" == x86_64 ) ]] || exit 64
    debug_slice="$2"
    shift
fi
case "${1:-}" in
    "") slices=(arm64 amd64) ;;
    arm64) slices=(arm64) ;;
    x86_64) slices=(amd64) ;;
    *) exit 64 ;;
esac
identity="$(python3 -I ../Scripts/signing.py --initialize)"
tags=
coreID=local.wayline.core
if [[ -n "$debug_slice" || ( $# == 0 && "${CONFIGURATION:-Debug}" != Release && "${WAYLINE_CONFIGURATION:-debug}" == debug ) ]]; then
    tags=wayline_debug
    coreID=local.wayline.core.dev
fi
if [[ $# == 0 || -n "$debug_slice" ]]; then
    python3 -I source.py --vendor
    for arch in "${slices[@]}"; do
        # Xcode also uses this path. A commit unrelated to the Core must not
        # change its signed code and force a privileged service reinstallation.
        GOARCH="$arch" go build -buildvcs=false -tags="$tags" -mod=vendor -ldflags="-linkmode=external" -o "$work/WaylineCore-$arch" .
    done
    if [[ -n "$debug_slice" ]]; then
        mv "$work/WaylineCore-${slices[0]}" "$work/WaylineCore"
    else
        xcrun lipo -create "$work"/WaylineCore-{arm64,amd64} -output "$work/WaylineCore"
    fi
else
    mkdir "$work/source"
    python3 -I source.py "$work/source"
    "$work/source/WaylineCore/compile.sh" "$1"
    mv "$work/source/WaylineCore/WaylineCore" "$work/WaylineCore"
fi
codesign --force -i "$coreID" --timestamp=none --sign "$identity" "$work/WaylineCore"
codesign --verify --strict --all-architectures -R="certificate leaf = H\"$identity\"" "$work/WaylineCore"
if [[ -n "$debug_slice" ]]; then
    mv "$work/WaylineCore" ".build/WaylineCore-debug-$debug_slice"
    exit 0
fi
if [[ $# != 0 ]]; then
    mv "$work/WaylineCore" ".build/WaylineCore-release-$1"
    mv "$work/source/WaylineCore-source.tar.gz" ".build/WaylineCore-release-$1.tar.gz"
    cp "$work/source/WaylineCore/COPYING" ".build/WaylineCore-release-$1.COPYING"
    exit 0
fi
for file in WaylineCore-arm64 WaylineCore-amd64 WaylineCore; do
    mv -f "$work/$file" ".build/$file"
done
