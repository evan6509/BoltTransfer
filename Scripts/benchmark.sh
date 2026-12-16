#!/bin/bash
# Optional two-Mac baseline. This does not change network settings.
set -euo pipefail
if [[ ${1:-} != server && ${1:-} != client ]]; then
    echo "Usage: Scripts/benchmark.sh server | client <other Mac's Thunderbolt IPv4 address>" >&2
    exit 2
fi
command -v iperf3 >/dev/null || { echo 'Install iperf3 on both Macs first.' >&2; exit 1; }
bridge=$(networksetup -listallhardwareports | awk '/^Hardware Port: Thunderbolt Bridge$/ {getline; print $2; exit}')
if [[ ! "$bridge" =~ ^bridge[0-9]+$ ]]; then
    echo "No Thunderbolt Bridge found." >&2
    exit 1
fi
address=$(ipconfig getifaddr "$bridge" || true)
if [[ -z "$address" ]]; then
    echo "No IPv4 address on $bridge. Check the cable and Thunderbolt Bridge." >&2
    exit 1
fi
echo "Using $bridge at $address"
if [[ $1 == server ]]; then
    echo "Run Scripts/benchmark.sh client $address on the second Mac. Stop this server with Control-C."
    exec iperf3 -s -B "$address%$bridge"
fi
peer=${2:-}
if [[ ! "$peer" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ || "$peer" == "$address" ]]; then
    echo "Provide the other Mac's Thunderbolt IPv4 address." >&2
    exit 2
fi
check_route() {
    if ! route -n get "$peer" | awk -v bridge="$bridge" '$1=="interface:" && $2==bridge {matched=1} END {exit !matched}'; then
        echo "Refusing to benchmark a route outside $bridge." >&2
        exit 1
    fi
}
for streams in 1 4; do
    for direction in forward reverse; do
        check_route
        echo "Direction $direction, $streams TCP stream(s)"
        args=(-c "$peer" -B "$address%$bridge" -P "$streams" -t 15 -O 2)
        if [[ $direction == reverse ]]; then args+=(-R); fi
        iperf3 "${args[@]}"
    done
done
