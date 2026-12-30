#!/bin/bash
# Signed, synthetic local-only integration suite. No subscription or app storage.
set -euo pipefail
umask 077
cd "$(dirname "$0")/.."
export GOWORK=off GOPROXY=off
source Scripts/modules.sh
work=$(mktemp -d /private/tmp/wayline-test.XXXXXXXX)
trap 'rm -r "$work"' EXIT
if [[ "${1:-}" == --race ]]; then
    python3 -I WaylineCore/source.py --vendor
    (cd WaylineCore && go test -mod=vendor -race -tags wayline_loopback -run '^(TestDNSColdHealth$|TestProvider)' -count=3)
    (cd WaylineCore && go build -race -mod=vendor -o "$work/race" .)
    python3 -B Tests/Runtime/run.py "$work/race" --race
    exit 0
fi
./WaylineCore/build.sh
cp WaylineCore/.build/WaylineCore "$work/WaylineCore"
build_modules "$(uname -m)" "$work"
xcrun swiftc "${flags[@]}" Tests/RuntimeSessionTests.swift "${objects[@]}" -o "$work/session"
if [[ "${1:-}" == --benchmark-providers ]]; then
    python3 -IB Tests/Runtime/provider_benchmark.py "$work/session" "$work/WaylineCore"
    exit 0
fi
if [[ "${1:-}" == --benchmark ]]; then
    "$work/session" "$work/WaylineCore" --benchmark
    exit 0
fi
xcrun swiftc "${flags[@]}" Tests/RuntimeFixture.swift "${objects[@]}" -o "$work/fixture"
(cd WaylineCore && WAYLINE_PROVIDER_FIXTURE="$work/fixture" go test -mod=vendor -race -tags wayline_compare -run '^TestProviderCompare' -count=1 -v)
(cd WaylineCore && go build -mod=vendor -tags wayline_loopback -o "$work/loopback" .)
python3 -B Tests/Runtime/run.py "$work/WaylineCore" "$work/fixture" --groups "$work/loopback" "$@"
Tests/Process/test.sh "$work/WaylineCore"
"$work/session" "$work/WaylineCore"
