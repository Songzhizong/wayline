#!/bin/bash
# No registration or mutation. Only run with explicit permission to probe the active lab.
set -euo pipefail
cd "$(dirname "$0")"
w=Work/root-auth
m=Artifacts/WaylineHelperLabC.app/Contents/MacOS/WaylineLabManager
[[ $EUID != 0 ]] || exit 77
shasum -a 256 -c Work/package.sha256
test "$("$m" status)" = enabled
"$m" probe
for method in status identity ping; do
    "$w/control" allow "$method"
    for client in wrongID adhoc; do
        echo "== $client"
        "$w/$client" deny "$method"
    done
done
"$w/control" badServerID status
"$w/control" badServerLeaf status
"$m" probe
