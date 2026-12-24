#!/bin/bash
# Test the real import and keychain with a disposable signer. Stub only the app, picker and build.
set -euo pipefail
cd "$(dirname "$0")/.."
root="$(mktemp -d)"
trap 'rm -rf "$root"' EXIT
export root
unset WAYLINE_LOCAL_P12
pass="$(/usr/bin/openssl rand -hex 24)"
printf '%s\n%s\n' "$pass" "$pass" | ./Scripts/create-release-identity.sh "$root" > "$root/result"
export WAYLINE_BUILD_IDENTITY="$(tail -1 "$root/result" | cut -d= -f2)"
mkdir -p "$root/test/Scripts" "$root/test/.build"
cp Scripts/{signing.py,with-release-keychain.sh} "$root/test/Scripts/"
# Keep the test destination separate from the actual user home and keychain preferences.
{
    echo 'set -euo pipefail
arch=test
stage="$(mktemp -d "$PWD/.build/mock.XXXXXXXX")"
export WAYLINE_LOCAL_STAGE="$stage"'
    sed -n '/^pending=$/,/^trap cleanup EXIT/p' Scripts/local-dmg.sh
    sed -n '/^official=/,/^unset pass encoded/p' Scripts/local-dmg.sh |
        sed 's|^official=.*|official="$root/new Mac"|;s|/usr/bin/osascript|./picker|'
} > "$root/test/run"
cd "$root/test"
cat > picker <<'PICK'
#!/bin/bash
[[ -z "${cancel:-}" ]] || exit 1
echo "$root/Wayline-Release.p12"
PICK
echo '#!/bin/bash
[[ -z "${WAYLINE_SIGNING_PASSWORD:-}${WAYLINE_SIGNING_P12:-}" ]] && touch built' > Scripts/build.sh
echo '#!/bin/bash
test -f built && touch packaged' > Scripts/dmg.sh
chmod +x picker Scripts/{build,dmg}.sh
target="$root/new Mac/Wayline-Release.p12"
bash run <<< 3
if cancel=yes bash run <<< 1; then exit 1; fi
if printf '1\nwrong\n' | bash run >/dev/null 2>&1; then exit 1; fi
if printf '1\n%s\n' "$pass" | WAYLINE_BUILD_IDENTITY=0000000000000000000000000000000000000000 bash run >/dev/null 2>&1; then exit 1; fi
[[ ! -e "$target" && ! -e built && -z "$(ls -A "$root/new Mac")" ]]
WAYLINE_LOCAL_P12="$root/Wayline-Release.p12" bash run <<< "$pass"
[[ -e packaged && ! -e "$target" ]]
rm built packaged
printf '2\n\n%s\n' "$pass" | bash run
cmp "$target" "$root/Wayline-Release.p12"
[[ "$(stat -f %Lp "$target")" == 600 && -e packaged ]]
rm built packaged
cancel=yes bash run <<< "$pass"
[[ -e packaged ]]
echo 'PASS local signing migration'
