#!/bin/bash
set -euo pipefail
out="$1"
cd "$(dirname "$0")/.."
export PATH="/opt/homebrew/bin:/usr/local/bin:$PATH"
core=WaylineCore/.build/WaylineCore
if [[ -n "${WAYLINE_SLICE:-}" ]]; then
    ./WaylineCore/build.sh "$WAYLINE_SLICE"
    core="$core-release-$WAYLINE_SLICE"
else
    ./WaylineCore/build.sh
fi
mkdir -p "$out/Helpers" "$out/Resources"
if [[ -n "${WAYLINE_SLICE:-}" ]]; then
    install -m 644 "$core.tar.gz" "$out/Resources/WaylineCore-source.tar.gz"
    install -m 644 "$core.COPYING" "$out/Resources/GPL-3.0.txt"
    install -m 644 WaylineCore/SOURCE.txt "$out/Resources/WaylineCore-SOURCE.txt"
fi
geo=Configuration/GeoIP
test "$(shasum -a 256 "$geo/Country.mmdb" | cut -d' ' -f1)" = "$(plutil -extract sha256 raw "$geo/Country.json")"
install -m 644 "$geo"/{Country.mmdb,Country.json,GeoIP-Attribution.txt} "$out/Resources/"
install -m 755 "$core" "$out/Helpers/WaylineCore"
shasum -a 256 "$out/Helpers/WaylineCore" | cut -d' ' -f1 | xxd -r -p > "$out/Resources/Core.sha256"
test "$(wc -c < "$out/Resources/Core.sha256")" -eq 32
