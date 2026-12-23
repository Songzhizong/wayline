#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
[[ $# -gt 0 ]] || { echo "Usage: $0 <release.dmg> [...]" >&2; exit 64; }
work="$(mktemp -d)"
trap 'rm -r "$work"' EXIT
xcrun swiftc -swift-version 6 -parse-as-library Wayline/App/{UpdateImage,UpdateArchive}.swift Tests/UpdateImageTests.swift -o "$work/check"
leaf="$(python3 -I Scripts/signing.py --release)"
for image in "$@"; do "$work/check" "$image" "$leaf"; done
