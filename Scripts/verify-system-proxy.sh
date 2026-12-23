#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
work="$(mktemp -d)"
trap 'rm -r "$work"' EXIT
xcrun swiftc -swift-version 6 -parse-as-library Tests/Helper/SystemRequest.swift -o "$work/request"
if [[ "$#" == 1 && "$1" == --compile-only ]]; then exit 0; fi
"$work/request" "$@"
