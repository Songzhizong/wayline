#!/bin/bash
# Test the real import and keychains with a disposable signer. Stub the app, picker and build.
set +x
set -euo pipefail
cd "$(dirname "$0")/.."
root="$(mktemp -d)"
login="$root/Library/Keychains/login.keychain-db"
cleanup() {
    if [[ -f "$login" ]]; then /usr/bin/security delete-keychain "$login"; fi
    rm -rf "$root"
}
trap cleanup EXIT
export root
unset WAYLINE_LOCAL_P12
mkdir -p "$root/Library/Keychains" "$root/test/Scripts"
/usr/bin/security create-keychain -p "$(/usr/bin/openssl rand -hex 24)" "$login"
pass="$(/usr/bin/openssl rand -hex 24)"
printf '%s\n%s\n' "$pass" "$pass" | ./Scripts/create-release-identity.sh "$root" > "$root/result"
export WAYLINE_BUILD_IDENTITY
WAYLINE_BUILD_IDENTITY="$(tail -1 "$root/result" | cut -d= -f2)"
cp Scripts/{signing.py,with-release-keychain.sh,LocalSigningPassword.swift} "$root/test/Scripts/"
# Redirect only script data paths. System tools keep their usual search-list preferences.
{
    sed '/^app=/,$d' Scripts/local-dmg.sh
    cat <<'STUB'
arch=test
export WAYLINE_LOCAL_STAGE="$stage"
STUB
    sed -n '/^official=/,/^image=/p' Scripts/local-dmg.sh | sed '$d'
} | sed "s|\$HOME/Library/|\$root/Library/|g;s|/usr/bin/osascript|./picker|" > "$root/test/Scripts/run"
cd "$root/test"
# shellcheck disable=SC2016 # Match the literal expression in the generated script.
grep -Fqx 'login="$root/Library/Keychains/login.keychain-db"' Scripts/run
cat > picker <<'PICK'
#!/bin/bash
[[ -z "${cancel:-}" ]] || exit 1
echo "$root/Wayline-Release.p12"
PICK
cat > Scripts/build.sh <<'BUILD'
#!/bin/bash
[[ -z "${WAYLINE_SIGNING_PASSWORD:-}${WAYLINE_SIGNING_P12:-}" ]] && touch built
BUILD
echo '#!/bin/bash
test -f built && touch packaged' > Scripts/dmg.sh
chmod +x picker Scripts/{build,dmg}.sh
official="$root/Library/Application Support/WaylineBuild/official"
target="$official/Wayline-Release.p12"
run() { bash Scripts/run "$@"; }
saved() {
    /usr/bin/security find-generic-password -a Wayline-Release.p12 -s local.wayline.build.release-p12 "$login" >/dev/null 2>&1
}
run <<< 3
if cancel=yes run <<< 1; then exit 1; fi
if printf '1\nwrong\ny\n' | run >/dev/null 2>&1; then exit 1; fi
if printf '1\n%s\ny\n' "$pass" | WAYLINE_BUILD_IDENTITY=0000000000000000000000000000000000000000 run >/dev/null 2>&1; then exit 1; fi
[[ ! -e "$target" && ! -e built && -z "$(ls -A "$official")" ]]
if saved; then exit 1; fi
WAYLINE_LOCAL_P12="$root/Wayline-Release.p12" run <<< "$pass"
[[ -e packaged && ! -e "$target" ]]
rm built packaged
printf '2\n\n%s\nn\n' "$pass" | run
cmp "$target" "$root/Wayline-Release.p12"
[[ "$(stat -f %Lp "$target")" == 600 && -e packaged ]]
if saved; then exit 1; fi
rm built packaged
printf '%s\n\n' "$pass" | run --install
saved
rm built packaged
cancel=yes run </dev/null
[[ -e packaged ]]
if WAYLINE_LOCAL_P12="$target" run </dev/null; then exit 1; fi

# Re-encrypt the same signing identity to exercise stale-password recovery.
newpass="$(/usr/bin/openssl rand -hex 24)"
extract() {
    old="$pass" /usr/bin/openssl pkcs12 -in "$root/Wayline-Release.p12" -passin env:old -nodes "$@"
}
new="$newpass" /usr/bin/openssl pkcs12 -export -in <(extract -nokeys) -inkey <(extract -nocerts) \
    -passout env:new -out "$target"
if printf 'wrong\ny\n' | run >/dev/null 2>&1; then exit 1; fi
printf '%s\ny\n' "$newpass" | run
rm built packaged
run --install </dev/null
[[ -e packaged ]]
rm built packaged
run --forget-password
run --forget-password
if saved; then exit 1; fi
[[ -s "$target" && ! -e built ]]
if run </dev/null; then exit 1; fi
# A missing keychain must not prevent a one-off build or redirect writes.
/usr/bin/security delete-keychain "$login"
printf '%s\ny\n' "$newpass" | run
[[ -e packaged && ! -e "$login" ]]
echo 'PASS local signing migration and password storage'
