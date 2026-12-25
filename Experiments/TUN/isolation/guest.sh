#!/bin/sh
# Run from read-only media. No route commands, packets or persistent settings.
set -eu
PATH=/usr/bin:/bin:/usr/sbin:/sbin
export PATH LC_ALL=C

inventory() {
    [ "$(sysctl -n kern.hv_vmm_present)" = 1 ] || return 1
    version=$(sw_vers -productVersion) || return 1
    [ "${version%%.*}" -ge 15 ] || return 1
    devices=$(ifconfig -l) || return 1
    loop=no
    seen=0
    for device in $devices; do
        case "$device" in
            lo0) loop=yes ;;
            gif0|stf0) ;;
            *) [ "$device" = "$left" ] || [ "$device" = "$right" ] || return 1
               seen=$((seen+1)) ;;
        esac
    done
    [ "$loop" = yes ] || return 1
    if [ -n "$left" ]; then [ "$seen" = 2 ] || return 1; fi
    addresses=$(ifconfig -a) || return 1
    printf '%s\n' "$addresses" | awk -v link="$left" '
        /^[^[:space:]]/ {device=$1}
        $1=="inet" && device=="lo0:" && $2=="127.0.0.1" {localip=1; next}
        $1=="inet" && link!="" && device==link ":" && $2=="203.0.113.5" && $4=="0xffffff00" {count++; next}
        $1=="inet6" && (($2=="::1" && device=="lo0:") || $2 ~ /^fe80:/) {next}
        $1=="inet" || $1=="inet6" {bad=1}
        END {exit !(localip && !bad && count+0==(link!="" ? 1 : 0))}' || return 1
    # Only accept empty/loopback and multicast tables plus the temporary link.
    table=$(netstat -rn) || return 1
    printf '%s\n' "$table" | awk -v link="$left" '
        /^Internet:$/ {v4=1; family=4; next}
        /^Internet6:$/ {v6=1; family=6; next}
        !family || !NF || $1=="Destination" {next}
        family==4 && ($1 ~ /^127([.\/]|$)/ || $1=="224.0.0/4" || $1=="224.0.0.251" || $1=="224.0.0.252" || $1=="255.255.255.255") {next}
        family==6 && ($1=="::1" || $1 ~ /^ff[0-9a-f]*:/ || $1 ~ /^fe80:/) {next}
        family==4 && link!="" && ($1=="203.0.113" || $1=="203.0.113/24" ||
            $1=="203.0.113.5" || $1=="203.0.113.255") {next}
        {bad=1}
        END {exit !(v4 && v6 && !bad)}'
}

left=
right=
if ! inventory; then
    echo "BLOCK: require an isolated macOS 15+ VM with no external interfaces or routes." >&2
    exit 1
fi
case "${1:-}" in
    --check) echo "PASS: guest inventory only. No lab default route."; exit 0 ;;
    --smoke) [ "$(id -u)" = 0 ] || exit 77 ;;
    *) exit 64 ;;
esac

# Fixed names are absent at entry. Never destroy a replacement with a new MAC.
mac() {
    details=$(ifconfig "$1") || return 1
    printf '%s\n' "$details" | awk '$1=="ether" {print $2; found=1} END {exit !found}'
}
cleanup() {
    result=$?
    trap - EXIT HUP INT TERM
    for iface in "$right" "$left"; do
        [ -n "$iface" ] || continue
        if [ "$iface" = "$left" ]; then saved=$left_mac; else saved=$right_mac; fi
        if [ -n "$saved" ] && current=$(mac "$iface") && [ "$current" = "$saved" ] &&
            ifconfig "$iface" destroy; then continue; fi
        echo "BLOCK: link ownership or cleanup uncertain. Restore the guest snapshot." >&2
        result=1
    done
    left=
    right=
    if ! inventory; then echo "BLOCK: guest baseline not restored." >&2; result=1; fi
    if [ "$result" = 0 ]; then echo "PASS: temporary guest link removed."; fi
    exit "$result"
}
left_mac=
right_mac=
trap cleanup EXIT
trap 'exit 1' HUP INT TERM
ifconfig feth40 create
left=feth40
left_mac=$(mac "$left")
ifconfig feth41 create
right=feth41
right_mac=$(mac "$right")
ifconfig "$left" peer "$right"
ifconfig "$right" up
ifconfig "$left" inet 203.0.113.5 netmask 255.255.255.0 up
for iface in "$left" "$right"; do
    if [ "$iface" = "$left" ]; then peer=$right; else peer=$left; fi
    details=$(ifconfig "$iface")
    printf '%s\n' "$details" | awk -v peer="$peer" '
        $1=="peer:" && $2==peer {paired=1}
        $1=="status:" && $2=="active" {active=1}
        END {exit !(paired && active)}'
done
inventory
printf '%s\n' "$table" | awk '
    ($1=="203.0.113" || $1=="203.0.113/24") && $4=="feth40" {found=1}
    END {exit !found}'
