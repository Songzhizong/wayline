#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
umask 077
[[ $EUID != 0 ]]
identity=$(../Helper/Scripts/identity.sh)
routes=../Network/Sources/CRoutes
mkdir -p .build
work=$(mktemp -d .build/recovery.XXXXXXXX)
trap 'rm -rf "$work"' EXIT
opts=(-mmacosx-version-min=15.0 -I"$routes/include")
xcrun clang "${opts[@]}" -c "$routes/Routes.c" -o "$work/routes.o"
opts+=(-Wall -Wextra -Werror)
build() {
    local name=$1
    shift
    xcrun clang "${opts[@]}" "$@" -o "$work/$name"
    codesign -f --timestamp=none -o runtime -i "local.wayline.tunlab.$name" -s "$identity" "$work/$name"
    codesign --verify --strict -R="identifier \"local.wayline.tunlab.$name\" and certificate leaf = H\"$identity\"" "$work/$name"
    mv -f "$work/$name" ".build/$name"
}
build recover recovery.c recover.c "$work/routes.o"
build check-network check_network.c "$work/routes.o"
if [[ ${1:-} == --test ]]; then
    xcrun clang "${opts[@]}" test_eligibility.c -o "$work/test-eligibility"
    "$work/test-eligibility"
    xcrun clang "${opts[@]}" test_address.c -o "$work/test-address"
    "$work/test-address"
    xcrun clang "${opts[@]}" test_holder.c -o "$work/test-holder"
    (cd "$work" && ./test-holder)
    xcrun clang "${opts[@]}" -DLAB_ADDRESS -DBATCH_FIXTURE test_batch.c recovery.c observations.c -o "$work/test-batch"
    (cd "$work" && ./test-batch)
    xcrun clang "${opts[@]}" -DLAB_ADDRESS -DBATCH_FIXTURE test_split.c recovery.c -o "$work/test-split"
    (cd "$work" && ./test-split)
    build probe -DLAB_FIXTURE recovery.c recover.c observations.c
    build holder recovery.c holder.c
    python3 -I -B test_recovery.py
fi
