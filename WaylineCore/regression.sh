#!/bin/bash
# Developer-only. Supply the unmodified extracted v1.19.36 release and
# optionally generated, synthetic positive fixtures. Never use live data.
set -euo pipefail
umask 077
if [[ $# -lt 1 ]]; then
    echo 'Usage: regression.sh <official-mihomo> [generated-fixture.yaml ...]' >&2
    exit 2
fi
project="$(cd "$(dirname "$0")" && pwd)"
work="$(realpath "$(mktemp -d "${TMPDIR:-/tmp}/wayline-regression.XXXXXXXX")")"
trap 'rm -r "$work"' EXIT
official="$work/mihomo"
cp "$1" "$official"
shift
case "$(shasum -a 256 "$official" | cut -d ' ' -f1)" in
    ab7097e9c93227b6f60db8640b3a5057d87e6120ccaaced8f3a4f2381569618d|a4b9f3608978cf383ec40ab542ffc0112e44e8ecf00ae7c61f57801040449506) ;;
    *) echo 'Unexpected mihomo v1.19.36 binary digest' >&2; exit 1 ;;
esac
i=0
for fixture in "$@"; do
    i=$((i+1))
    cp "$fixture" "$work/compiled-$i"
done
(cd "$project" && export GOWORK=off && python3 -I source.py --vendor && go build -mod=vendor -o "$work/WaylineCore" .)
cd "$work"
offline=(/usr/bin/env -i HOME="$work" TMPDIR="$work" /usr/bin/sandbox-exec -D "WORK=$work" -D "USERHOME=$HOME"
         -p '(version 1)(allow default)(deny network*)(deny file-write*)(deny file-read* (subpath (param "USERHOME")))(allow file-read* file-write* (subpath (param "WORK")) (literal "/dev/null"))')
compare() {
    local expected="$1" fixture="$2" status=0
    "${offline[@]}" "$work/WaylineCore" check < "$fixture" > report.json 2>/dev/null || status=$?
    [[ $status -eq $expected ]]
    grep -q '"mihomoVersion":"v1.19.36"' report.json
    if [[ $expected == 0 ]]; then
        grep -q '"valid":true' report.json
    else
        grep -q '"invalid_rule"' report.json
    fi
    status=0
    "${offline[@]}" "$official" -d "$work" -t -f - < "$fixture" >/dev/null 2>&1 || status=$?
    [[ $status -eq $expected ]]
    echo "$fixture passed"
}
for ((n=1; n<=i; n++)); do
    compare 0 "compiled-$n"
done
cat > positive <<'YAML'
mode: rule
proxies:
  - {name: relay, type: socks5, server: relay.example.org, port: 1080}
  - {name: sample, type: naive, server: proxy.example.org, port: 443}
  - {name: chain, type: http, server: exit.example.org, port: 8080, dialer-proxy: relay}
proxy-groups:
  - {name: group, type: select, proxies: [chain], default-selected: chain, empty-fallback: REJECT}
rule-providers:
  work: {type: inline, behavior: domain, payload: [work.example.org]}
rules:
  - AND,((PROCESS-NAME,ssh),(DST-PORT,22)),chain
  - AND,((PROCESS-NAME,ssh),(DST-PORT,22),(NETWORK,UDP)),REJECT
  - AND,((IN-TYPE,TUN),(IP-CIDR,192.168.0.0/16,no-resolve)),DIRECT
  - RULE-SET,work,group
  - DST-PORT,65535,sample
  - MATCH,REJECT
YAML
printf 'mode: rule\nrules: ["MATCH,missing"]\n' > negative
printf 'mode: rule\nrules: ["DST-PORT,65537,REJECT","MATCH,DIRECT"]\n' > overflow
compare 0 positive
compare 1 negative
compare 1 overflow
