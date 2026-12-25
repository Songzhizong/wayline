#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
umask 077
[[ $EUID != 0 ]]
case ${1:-} in
    --build|--live-no-route|--build-mihomo|--live-mihomo-no-route) ;;
    --build-mihomo-*|--live-mihomo-*)
        case ${1#*-mihomo-} in
            address|host|traffic|faults|startup|lifetime|ownership) ;;
            *) exit 64 ;;
        esac ;;
    *) echo "Select an explicit build or live mode from Experiments/TUN/README.md" >&2; exit 64 ;;
esac
./build-recovery.sh
identity=$(../Helper/Scripts/identity.sh)
work=$(mktemp -d .build/utun.XXXXXXXX)
trap 'rm -rf "$work"' EXIT
install_id=$(uuidgen)
extra=()
if [[ $1 == *mihomo* ]]; then
    extra=(-DEXPECT_STACK)
    if [[ $1 != --build-mihomo && $1 != --live-mihomo-no-route ]]; then
        if [[ $1 == *-lifetime ]]; then
            extra+=(-DLAB_LIFETIME -DLAB_TRAFFIC -DLAB_TARGET_ROUTE -DLAB_EMBED recover.c)
            xcrun clang -Wall -Wextra -Werror test_lifetime.c -o "$work/test-lifetime"
            "$work/test-lifetime"
        fi
        if [[ $1 == *-faults || $1 == *-startup ]]; then
            extra+=(-DLAB_MONITOR -DLAB_TARGET_ROUTE recover.c)
            if [[ $1 == *-startup ]]; then extra+=(-DLAB_STARTUP); else extra+=(-DLAB_TRAFFIC); fi
            xcrun clang -Wall -Wextra -Werror test_monitor.c -o "$work/test-monitor"
            "$work/test-monitor"
        fi
        if [[ $1 == *-ownership ]]; then extra+=(-DLAB_CONFLICT -DLAB_TRAFFIC -DLAB_TARGET_ROUTE); fi
        if [[ $1 == *-traffic ]]; then extra+=(-DLAB_TRAFFIC -DLAB_TARGET_ROUTE); fi
        if [[ $1 == *-host ]]; then extra+=(-DLAB_TARGET_ROUTE); fi
        routes=../Network/Sources/CRoutes
        xcrun clang -mmacosx-version-min=15.0 -I"$routes/include" -c "$routes/Routes.c" -o "$work/routes.o"
        extra+=(-DLAB_ADDRESS -I"$routes/include" "$work/routes.o")
    fi
    core="$PWD/../../WaylineCore"
    (cd "$core" && GOWORK=off GOPROXY=off python3 -I source.py --vendor)
    mkdir "$work/go"
    shared=../../Packages/WaylineKit/Sources/CWaylineTUN
    cp "$core/go.mod" "$core/go.sum" mihomo/*.go channel.h \
        "$shared"/{recovery.c,recovery.h,split.h,eligibility.h,batch.h,address.h,CRoutes.h} "$work/go/"
    ln -s "$core/vendor" "$work/go/vendor"
    source_dir=$PWD
    (
        cd "$work/go"
        export GOWORK=off GOPROXY=off CGO_ENABLED=1 MACOSX_DEPLOYMENT_TARGET=15.0
        printf '#define STACK_RECEIVER 1\n#define LEAF "%s"\n#define INSTALL "%s"\n' "$identity" "$install_id" > utun.c
        if [[ $1 == *-startup ]]; then echo '#define LAB_STARTUP 1' >> utun.c; fi
        if [[ $1 == *-lifetime ]]; then echo '#define LAB_LIFETIME 1' >> utun.c; fi
        cat "$source_dir/utun.c" >> utun.c
        go test -mod=vendor -trimpath .
        go build -mod=vendor -trimpath -buildvcs=false -ldflags="-linkmode=external -s -w" -o ../receiver .
    )
fi
xcrun clang "${extra[@]+"${extra[@]}"}" -mmacosx-version-min=15.0 -Wall -Wextra -Werror -DLEAF="\"$identity\"" \
    -DINSTALL="\"$install_id\"" utun.c recovery.c -framework CoreFoundation -framework Security -lbsm -o "$work/lab"
for role in creator receiver; do
    [[ -e "$work/$role" ]] || cp "$work/lab" "$work/$role"
    codesign -f --timestamp=none -o runtime -i "local.wayline.tunlab.$role" -s "$identity" "$work/$role"
    codesign --verify --strict "$work/$role"
done
cp .build/recover "$work/recover"
if [[ $1 == --live-* ]]; then
    python3 -I -B live.py "$work" "$identity" "$1"
    if [[ $1 == --live-mihomo-* && $1 != *-faults && $1 != *-startup ]]; then
        echo "PASS Mihomo Mips start, listener close and fd release before process exit"
    fi
fi
