#!/bin/bash
set -euo pipefail
umask 077
cd "$(dirname "$0")/.."
export GOPROXY=off GOSUMDB=off GOWORK=off GOENV=off GOTOOLCHAIN=local GOTELEMETRY=off GOFLAGS="" GOOS=darwin CGO_ENABLED=1
export MACOSX_DEPLOYMENT_TARGET=15.0 CGO_CFLAGS="-O2 -g -mmacosx-version-min=15.0" CGO_LDFLAGS="-mmacosx-version-min=15.0"
mkdir -p .build/phase3 .build/phase2
[[ "$(go env GOVERSION)" == go1.27.5 ]]
./lab.sh test
./lab.sh build
(
  cd GoProbe
  [[ "$(go list -mod=readonly -m -f '{{.Version}}' github.com/metacubex/mihomo)" == v1.19.35 ]]
  out=../.build/phase3
  clang support/guard.c -o ../.build/phase2/guard
  sandbox-exec -p '(version 1)(allow default)(deny network*)' ../.build/phase2/guard deny
  ./run-local guard allow
  go test -count=1 -mod=readonly -exec "/usr/bin/sandbox-exec -f ../../loop.sb" ./cmd/paths
  go vet -mod=readonly ./cmd/paths
  go vet -mod=readonly -tags approved_t1 ./cmd/paths
  go build -mod=readonly -o ../.build/phase2/probe .
  go build -mod=readonly -ldflags="-linkmode=external" -o "$out/paths" ./cmd/paths
  swiftc -swift-version 6 -target "$(uname -m)-apple-macosx15.0" ../Phase3/Native.swift -o "$out/nw"
  swiftc -swift-version 6 -target "$(uname -m)-apple-macosx15.0" Native.swift -o ../.build/phase2/native
)
python3 -I Phase3/verify.py
