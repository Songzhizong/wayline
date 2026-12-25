#!/bin/bash
# Standalone build from the exact source tree shipped with the release.
set -euo pipefail
cd "$(dirname "$0")"
case "${1:-}" in
    arm64) export GOARCH=arm64 ;;
    x86_64) export GOARCH=amd64 ;;
    *) echo "usage: ./compile.sh arm64|x86_64" >&2; exit 64 ;;
esac
export GOWORK=off GOOS=darwin CGO_ENABLED=1 MACOSX_DEPLOYMENT_TARGET=15.0
export CGO_CFLAGS="-O2 -g -mmacosx-version-min=15.0"
export CGO_LDFLAGS="-mmacosx-version-min=15.0"
go build -tags='' -mod=vendor -trimpath -buildvcs=false -ldflags="-linkmode=external -s -w" -o WaylineCore .
