#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
umask 077
export GOPROXY=off GOSUMDB=off GOWORK=off GOENV=off GOTOOLCHAIN=local GOTELEMETRY=off GOFLAGS="" GOOS=darwin CGO_ENABLED=1
export MACOSX_DEPLOYMENT_TARGET=15.0 CGO_CFLAGS="-O2 -g -mmacosx-version-min=15.0" CGO_LDFLAGS="-mmacosx-version-min=15.0"
[[ "$(go env GOVERSION)" == go1.27.5 ]]
[[ "$(go list -mod=readonly -m -f '{{.Version}}' github.com/metacubex/mihomo)" == v1.19.35 ]]
out=../.build/phase2
mkdir -p "$out"
clang support/guard.c -o "$out/guard"
sandbox-exec -p '(version 1)(allow default)(deny network*)' "$out/guard" deny
./run-local guard allow
swiftc -swift-version 6 -target "$(uname -m)-apple-macosx15.0" Native.swift -o "$out/native"
go build -mod=readonly -ldflags="-linkmode=external" -o "$out/probe" .
python3 -I overlay.py "$out"
go build -mod=readonly -ldflags="-linkmode=external" -modfile "$out/test.mod" -overlay "$out/overlay.json" -tags synthetic -o "$out/refresh" .
