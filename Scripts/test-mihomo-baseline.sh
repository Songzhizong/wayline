#!/bin/bash
# Phase 0. Compare the locked module with the normal Wayline build on isolated inputs.
set -euo pipefail
umask 077
cd "$(dirname "$0")/.."
export GOWORK=off GOPROXY=off
work="$(mktemp -d /private/tmp/wayline-baseline.XXXXXXXX)"
trap 'rm -r "$work"' EXIT
(
    cd WaylineCore
    version="$(go list -mod=readonly -m -f '{{if not .Replace}}{{.Version}}{{end}}' github.com/metacubex/mihomo)"
    [[ "$version" == v1.19.36 ]] || { echo "Review the upstream baseline before changing Mihomo" >&2; exit 1; }
    echo "Mihomo $version / $(go version) / $(git rev-parse --short HEAD)"
    # No Wayline patches or build tags in the reference.
    go build -buildvcs=false -mod=readonly -o "$work/native" ../Tests/Runtime/native.go
    python3 -IB source.py --vendor
    go build -buildvcs=false -mod=vendor -o "$work/core" .
    go build -buildvcs=false -mod=vendor -tags wayline_loopback -o "$work/loop" .
    go test -c -buildvcs=false -mod=vendor -race -o "$work/tests" .
)
source Scripts/modules.sh
build_modules "$(uname -m)" "$work"
xcrun swiftc "${flags[@]}" Tests/RuntimeFixture.swift "${objects[@]}" -o "$work/fixture"
python3 -uB Tests/Runtime/mihomo_baseline.py "$work" "$@"
