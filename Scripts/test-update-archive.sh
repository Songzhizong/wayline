#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
work="$(mktemp -d)"
trap 'rm -r "$work"' EXIT
xcrun swiftc -swift-version 6 -parse-as-library Wayline/App/UpdateArchive.swift Tests/UpdateArchiveTests.swift -o "$work/check"
"$work/check" "${1:-.build/Wayline.app}"
