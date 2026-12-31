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
    go test -mod=vendor -c -o "$work/check.test" .
    # Exercise real local sockets under the same policy as the runtime suite.
    # Keep the parser and offline checks completely network-free.
    loopback='^Test(ProviderDiagnosticPrivacy|ProviderHealthDuringRefresh|ProviderNativeHTTP|ProviderHTTP|ProviderZeroIntervalRefresh|DNS|Service|StandaloneServiceComparison|Endpoint|ChainTiming|DraftChain|DelayCustom|DelayUses|DelayRespects|LocalTCPPeerAfterUpdate|DailyTUN|DynamicTUN|NativeTUN|TUNDNSPersonalOutletProbe|TUNDNSStatistics|TUNDNSHotPolicyAndProbes|TUNPolicyRevokedDuringUpstream|TUNProbeSocket|SingleTargetRejectsMissingRights)'
    policy="$(python3 -IB -c 'import sys; sys.path.insert(0, "../Tests/Runtime"); from run import SANDBOX; print(SANDBOX)')"
    /usr/bin/sandbox-exec -p "$policy" "$work/check.test" -test.run "$loopback"
    WAYLINE_SYNTHETIC_DB="$work/synthetic.metadb" /usr/bin/sandbox-exec -p '(version 1)(allow default)(deny network*)' "$work/check.test" -test.skip "$loopback"
)
WAYLINE_CHECK_BUILD="$work" ./Scripts/test.sh
if [[ $# == 1 ]]; then
    WaylineCore/regression.sh "$1" "$work"/fixture-*.yaml
fi
