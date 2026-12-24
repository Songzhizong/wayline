#!/bin/bash
# Exercise real codesign using only disposable test material.
set -euo pipefail
cd "$(dirname "$0")/.."
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
export WAYLINE_SIGNING_PASSWORD="$(/usr/bin/openssl rand -hex 24)"
create() {
    printf '%s\n%s\n' "$WAYLINE_SIGNING_PASSWORD" "$WAYLINE_SIGNING_PASSWORD" |
        ./Scripts/create-release-identity.sh "$work"
}
create > "$work/result"
if create 2>/dev/null; then exit 1; fi
export WAYLINE_BUILD_IDENTITY="$(tail -1 "$work/result" | cut -d= -f2)"
export WAYLINE_SIGNING_P12="$(/usr/bin/base64 -i "$work/Wayline-Release.p12")"
[[ "$WAYLINE_BUILD_IDENTITY" =~ ^[A-F0-9]{40}$ ]]
if WAYLINE_BUILD_IDENTITY=0000000000000000000000000000000000000000 \
    ./Scripts/with-release-keychain.sh true >/dev/null 2>&1; then exit 1; fi
cp /usr/bin/true "$work/probe"
./Scripts/with-release-keychain.sh bash -eu -c '
    [[ -z "${WAYLINE_SIGNING_PASSWORD:-}${WAYLINE_SIGNING_P12:-}" ]]
    [[ "$(python3 -I Scripts/signing.py --initialize)" == "$WAYLINE_BUILD_IDENTITY" ]]
    echo "$WAYLINE_RELEASE_KEYCHAIN" > "$1/path"
    codesign --force --timestamp=none --sign "$WAYLINE_BUILD_IDENTITY" "$1/probe"
    codesign --verify --strict -R="certificate leaf = H\"$WAYLINE_BUILD_IDENTITY\"" "$1/probe"
' bash "$work"
[[ ! -e "$(cat "$work/path")" ]]
echo 'PASS release signing'
