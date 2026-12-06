#!/bin/sh
# Disposable Linux namespace: real nftables and policy routing, no production router.
set -eu
cd "$(dirname "$0")/.."
W=$(mktemp -d)
trap 'rm -rf "$W"' EXIT
BASE="$W/base"
sed -n '/^# BEGIN RETURN MODULE/,/^# END RETURN MODULE/p' sb.sh > "$W/module"
. "$W/module"
RP_GATEWAY=192.168.50.1
RP_DEV=br-lan
RP_LOCAL=192.168.50.2
RP_NET=192.168.50.0/24
RP_NETADDR=192.168.50.0
RP_BROADCAST=192.168.50.255
RP_PROBE=192.168.50.3
RP_MAC=02:00:00:00:00:01
RP_CONFIG="$W/return.nft"
ip link add "$RP_DEV" type dummy
ip link set "$RP_DEV" up
ip -4 addr add "$RP_LOCAL/24" dev "$RP_DEV"
ip -4 route add default via "$RP_GATEWAY" dev "$RP_DEV"
rp_rules > "$RP_CONFIG"
rp_service > "$W/service"
nft -c -f "$RP_CONFIG"
# Source generated functions rather than invoke the OpenWrt rc.common interpreter.
. "$W/service"
check_lan
# Generated service hardcodes a temp path under /etc only for canonicalization;
# the namespace itself isolates all live route and nft changes.
start
verify
if ! rp_exact; then
    echo '===== expected ====='
    rp_rules
    echo '===== live ====='
    nft -s list table inet "$RP_NFT"
    exit 1
fi
before=$(nft -s list table inet "$RP_NFT")
start
verify
[ "$(nft -s list table inet "$RP_NFT")" = "$before" ]
stop
[ -z "$(routes)" ]
[ -z "$(policy)" ]
if table_exists; then exit 1; fi
# Foreign rule at the same priority must be rejected and preserved.
ip -4 rule add pref "$priority" to 198.51.100.0/24 lookup main
if (start); then echo 'unexpected success on priority collision'; exit 1; fi
ip -4 rule show | grep -F '198.51.100.0/24'
[ -z "$(routes)" ]
if table_exists; then exit 1; fi
ip -4 rule del pref "$priority" to 198.51.100.0/24 lookup main
# Foreign nft table must not be deleted or overwritten.
nft add table inet "$nft_table"
if (start); then echo 'unexpected success on table collision'; exit 1; fi
table_exists
[ -z "$(routes)" ]
[ -z "$(policy)" ]
nft delete table inet "$nft_table"
# Simulate a final route verification failure after all resources were added.
# Must invoke start outside an if/|| context to keep errexit active.
ip() {
    case "$*" in *"route get $probe from $local_ip mark $mark"*) return 1;; esac
    command ip "$@"
}
set +e
(start)
rc=$?
set -e
[ "$rc" != 0 ]
unset -f ip
[ -z "$(routes)" ]
[ -z "$(policy)" ]
if table_exists; then exit 1; fi
start
verify
stop
echo 'real namespace lifecycle checks passed'
