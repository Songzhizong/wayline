#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
umask 077
out=Work/root-auth
mkdir -p "$out" Work/cache Work/temp
export TMPDIR="$PWD/Work/temp"
leaf=$(../Scripts/identity.sh)
echo "let leaf = \"$leaf\"" > "$out/Signing.swift"
for arch in arm64 x86_64; do
    xcrun swiftc -swift-version 6 -target "$arch-apple-macosx15.0" -module-cache-path Work/cache \
        ../Sources/Shared.swift Identity.swift "$out/Signing.swift" AuthClient.swift -o "$out/$arch"
done
xcrun lipo -create "$out/arm64" "$out/x86_64" -output "$out/base"
for name in control wrongID adhoc; do
    key=$leaf
    id=local.wayline.helperlab.c.app
    if [[ $name == wrongID ]]; then id=local.wayline.helperlab.c.testclient; fi
    if [[ $name == adhoc ]]; then key=-; fi
    bin=$out/$name
    cp "$out/base" "$bin"
    codesign -f -s "$key" -i "$id" --options runtime --timestamp=none "$bin"
    codesign --verify --strict --all-architectures "$bin"
    echo "== $name"
    codesign -dvv "$bin" 2>&1 | grep -E '^Identifier|^Signature|^Authority|^Format'
    if codesign --verify --all-architectures -R="identifier \"local.wayline.helperlab.c.app\" and certificate leaf = H\"$leaf\"" "$bin" 2>/dev/null; then
        test "$name" = control
        echo 'static match'
    else
        test "$name" != control
        echo 'static mismatch'
    fi
done
