#!/bin/bash
set -euo pipefail
out="$1"
cd "$(dirname "$0")/.."
export PATH="$PATH:/opt/homebrew/bin:/usr/local/bin"
core=WaylineCore/.build/WaylineCore
mkdir -p "$out/Helpers" "$out/Resources"
if [[ -n "${WAYLINE_SLICE:-}" && "${WAYLINE_CONFIGURATION:-debug}" == release ]]; then
    ./WaylineCore/build.sh "$WAYLINE_SLICE"
    core="$core-release-$WAYLINE_SLICE"
    if [[ -z "${WAYLINE_LOCAL_STAGE:-}" ]]; then
        shasum -a 256 < "$core.tar.gz" | cut -d' ' -f1 > "$out/Resources/WaylineCore-source.sha256"
    fi
    install -m 644 "$core.COPYING" "$out/Resources/GPL-3.0.txt"
    python3 -I Scripts/core-notices.py "$core.tar.gz" > "$out/Resources/WaylineCore-Notices.txt"
    install -m 644 WaylineCore/SOURCE.txt "$out/Resources/WaylineCore-SOURCE.txt"
elif [[ -n "${WAYLINE_SLICE:-}" ]]; then
    ./WaylineCore/build.sh --debug "$WAYLINE_SLICE"
    core="$core-debug-$WAYLINE_SLICE"
else
    ./WaylineCore/build.sh
fi
geo=Configuration/GeoIP
test "$(shasum -a 256 "$geo/Country.mmdb" | cut -d' ' -f1)" = "$(plutil -extract sha256 raw "$geo/Country.json")"
install -m 644 "$geo"/{Country.mmdb,Country.json,GeoIP-Attribution.txt} "$out/Resources/"
install -m 755 "$core" "$out/Helpers/WaylineCore"
shasum -a 256 "$out/Helpers/WaylineCore" | cut -d' ' -f1 | xxd -r -p > "$out/Resources/Core.sha256"
test "$(wc -c < "$out/Resources/Core.sha256")" -eq 32
