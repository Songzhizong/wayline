#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
[[ $EUID != 0 ]]
umask 077
/bin/sh -n guest.sh
python3 -I -B test.py
mkdir -p ../.build
work=$(mktemp -d ../.build/isolation.XXXXXXXX)
trap 'rm -rf "$work"' EXIT
mkdir "$work/src"
cp guest.sh "$work/src/guest.sh"
chmod 444 "$work/src/guest.sh"
hdiutil makehybrid -iso -joliet -default-volume-name WL_ISOLATE -publisher Wayline \
    -preparer Wayline -o "$work/lab.iso" "$work/src"
# Verify the entire media payload without mounting it.
[[ "$(bsdtar -tf "$work/lab.iso" | sed -e 's|^\./||' -e '/^$/d')" = guest.sh ]]
bsdtar -xOf "$work/lab.iso" | cmp - guest.sh
mv "$work/lab.iso" ../.build/WL_ISOLATE.iso
shasum -a 256 ../.build/WL_ISOLATE.iso guest.sh
