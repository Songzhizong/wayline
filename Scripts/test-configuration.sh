#!/bin/bash
# Run only synthetic inputs. The official release is optional and never linked into the app.
set -euo pipefail
umask 077
export GOWORK=off
cd "$(dirname "$0")/.."
work="$(mktemp -d "${TMPDIR:-/tmp}/wayline-compiler.XXXXXXXX")"
trap 'rm -r "$work"' EXIT
(
    cd WaylineCore
    ./build.sh
    cp .build/WaylineCore "$work/WaylineCore"
    go test -mod=readonly -c -o "$work/check.test" .
    # The service check spins up its own HTTP loopback listener.
    "$work/check.test" -test.run '^TestServiceHTTP$'
    WAYLINE_SYNTHETIC_DB="$work/synthetic.metadb" /usr/bin/sandbox-exec -p '(version 1)(allow default)(deny network*)' "$work/check.test" -test.skip '^TestServiceHTTP$'
)
WAYLINE_CHECK_BUILD="$work" ./Scripts/test.sh
if [[ $# == 1 ]]; then
    WaylineCore/regression.sh "$1" "$work"/fixture-*.yaml
fi
