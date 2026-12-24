#!/bin/bash
# Run a trusted release command with a disposable macOS keychain.
set -euo pipefail
umask 077
[[ $# -gt 0 && "${WAYLINE_BUILD_IDENTITY:-}" =~ ^[A-F0-9]{40}$ ]] || exit 1
work="$(mktemp -d)"
chain="$work/signing.keychain-db"
cleanup() {
    rm -f "$work/identity.pem" "$work/release.p12"
    if [[ -f "$chain" ]]; then security delete-keychain "$chain"; fi
    rm -rf "$work"
}
trap cleanup EXIT
password="$(/usr/bin/openssl rand -hex 32)"
security create-keychain -p "$password" "$chain"
security set-keychain-settings -lut 21600 "$chain"
security unlock-keychain -p "$password" "$chain"
printf '%s' "${WAYLINE_SIGNING_P12:?}" | /usr/bin/base64 -D > "$work/release.p12"
unset WAYLINE_SIGNING_P12
# Decode in a private directory for macOS versions with legacy PKCS#12 import.
export WAYLINE_SIGNING_PASSWORD="${WAYLINE_SIGNING_PASSWORD:?}"
/usr/bin/openssl pkcs12 -in "$work/release.p12" -passin env:WAYLINE_SIGNING_PASSWORD -nodes -out "$work/identity.pem"
unset WAYLINE_SIGNING_PASSWORD
security import "$work/identity.pem" -k "$chain" -f pemseq -x -T /usr/bin/codesign
rm "$work/release.p12" "$work/identity.pem"
security set-key-partition-list -S apple-tool:,apple:,codesign: -s -k "$password" "$chain" >/dev/null
unset password
export WAYLINE_RELEASE_KEYCHAIN="$chain"
python3 -I Scripts/signing.py --release >/dev/null
# codesign also needs the identity on the search list. delete-keychain removes it.
python3 -I - "$chain" <<'PY'
import shlex, subprocess, sys
cmd = ['security', 'list-keychains', '-d', 'user']
paths = shlex.split(subprocess.check_output(cmd, text=True))
if sys.argv[1] not in paths:
    subprocess.run([*cmd, '-s', sys.argv[1], *paths], check=True)
PY
umask 022
"$@"
