#!/bin/sh
# Pure parser/render fixtures. No live router, network or root access.
set -eu
cd "$(dirname "$0")/.."
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
sed -n '/^# BEGIN RETURN MODULE/,/^# END RETURN MODULE/p' sb.sh > "$tmp/module"
BASE="$tmp/base"
. "$tmp/module"
say() { printf '%s\n' "$*"; }
eq() { [ "$1" = "$2" ] || { printf 'expected %s; got %s\n' "$2" "$1" >&2; exit 1; }; }
bad() { if "$@" >/dev/null 2>&1; then echo "unexpected success: $*" >&2; exit 1; fi; }
eq "$(printf 'default via 10.0.0.1 dev br-lan proto static\n' | rp_default)" '10.0.0.1 br-lan'
bad rp_ipv4 10.0.0.256
bad rp_ipv4 10.00.0.1
bad rp_ipv4 10.0.0
rp_ipv4 10.0.0.2
rp_mac 60:be:b4:0e:6b:e8
bad rp_mac 61:be:b4:0e:6b:e8
bad rp_mac 00:00:00:00:00:00
if printf 'default via 10.0.0.1 dev br-lan\ndefault via 10.0.1.1 dev eth1\n' | rp_default; then exit 1; fi
if printf 'default nexthop via 10.0.0.1 dev br-lan weight 1\n' | rp_default; then exit 1; fi
eq "$(printf '    inet 10.0.0.2/24 brd 10.0.0.255 scope global br-lan\n' | rp_addr)" 10.0.0.2/24
if printf 'inet 10.0.0.2/24 scope global br-lan\ninet 10.0.0.3/24 scope global br-lan\n' | rp_addr; then exit 1; fi
eq "$(rp_network 10.0.0.2/24 10.0.0.1)" '10.0.0.0/24 10.0.0.255 10.0.0.3'
eq "$(rp_network 192.168.45.11/23 192.168.44.1)" '192.168.44.0/23 192.168.45.255 192.168.44.2'
eq "$(rp_network 192.168.1.253/29 192.168.1.249)" '192.168.1.248/29 192.168.1.255 192.168.1.250'
bad rp_network 10.0.0.2/24 10.0.1.1
bad rp_network 10.0.0.2/24 10.0.0.2
bad rp_network 10.0.0.2/24 10.0.0.255
bad rp_network 10.0.0.2/31 10.0.0.3
bad rp_network 10.0.0.2/30 10.0.0.1
eq "$(printf '10.0.0.1 dev br-lan lladdr 60:be:b4:0e:6b:e8 STALE\n' | rp_neighbor 10.0.0.1 br-lan)" 60:be:b4:0e:6b:e8
if printf '10.0.0.1 dev br-lan FAILED\n' | rp_neighbor 10.0.0.1 br-lan; then exit 1; fi
if printf '10.0.0.1 dev br-lan lladdr 60:be:b4:0e:6b:e8 REACHABLE\n10.0.0.1 dev br-lan lladdr 60:be:b4:0e:6b:e9 STALE\n' | rp_neighbor 10.0.0.1 br-lan; then exit 1; fi
printf '10.0.0.1 dev br-lan src 10.0.0.2 uid 0\n' | rp_direct br-lan 10.0.0.2
if printf '10.0.0.1 via 10.0.0.254 dev br-lan src 10.0.0.2\n' | rp_direct br-lan 10.0.0.2; then exit 1; fi
RP_DEV=br-lan RP_GATEWAY=10.0.0.1 RP_MAC=60:be:b4:0e:6b:e8
RP_LOCAL=10.0.0.2 RP_NET=10.0.0.0/24 RP_NETADDR=10.0.0.0 RP_BROADCAST=10.0.0.255
rp_rules > "$tmp/rules.nft"
grep -F 'ether saddr 60:be:b4:0e:6b:e8 ip saddr 10.0.0.0/24' "$tmp/rules.nft"
grep -F 'ct original proto-dst 443 tcp flags & (syn | ack) == syn' "$tmp/rules.nft"
grep -F 'ct direction reply ct status dnat ct mark & 0x40000000 == 0x40000000' "$tmp/rules.nft"
eq "$(rp_expected_rule)" '8996: from all to 10.0.0.0/24 fwmark 0x40000000/0x40000000 lookup 19914'
eq "$(rp_expected_route)" '10.0.0.0/24 via 10.0.0.1 dev br-lan onlink'
RP_PROBE=10.0.0.3
rp_service > "$tmp/service"
rp_hotplug > "$tmp/hotplug"
sh -n "$tmp/service"
sh -n "$tmp/hotplug"
grep -F 'START=98' "$tmp/service"
grep -F 'network=' "$tmp/service"
grep -F 'ct' "$tmp/rules.nft" >/dev/null
bad rp_dispatch install
bad rp_dispatch install --yes
# Isolate ownership and backup tests to fixture paths; never call live ip/nft.
RP_INIT="$tmp/service"; RP_CONFIG="$tmp/rules.nft"; RP_HOTPLUG="$tmp/hotplug"
rp_state_dir
rp_save_manifest adopted
eq "$(rp_mode)" adopted
rp_owned
dest=$(rp_snapshot adopted)
rp_snapshot_check "$dest"
printf '\n# change\n' >> "$RP_INIT"
bad rp_owned
cp -p "$dest/service" "$RP_INIT"
rp_owned
printf 'corrupt\n' >> "$dest/hotplug"
bad rp_snapshot_check "$dest"
eq "$(rp_exclusions)" '10.0.0.0, 10.0.0.1, 10.0.0.2, 10.0.0.255'
RP_GATEWAY=10.0.0.254
eq "$(rp_exclusions)" '10.0.0.0, 10.0.0.2, 10.0.0.254, 10.0.0.255'
RP_GATEWAY=10.0.0.1
# Compare full rendered rules; changing the port must fail.
nft() { cat "$RP_CONFIG"; }
rp_exact
# Reproduce nft 1.1.x output: tabs, blank chain separation, no redundant protocol.
awk '{gsub(/^    /,"\t");gsub(/^    /,"\t");gsub(/meta l4proto tcp ct direction original/,"ct direction original");if($0~/chain return_through_ikuai/)print "";print}' "$RP_CONFIG" > "$tmp/nft116"
[ "$(rp_shape < "$tmp/nft116")" = "$(rp_shape < "$RP_CONFIG")" ]
sed 's/tcp flags \& (syn | ack) == syn/tcp flags syn \/ syn,ack/' "$RP_CONFIG" > "$tmp/canonical"
[ "$(rp_shape < "$tmp/canonical")" = "$(rp_shape < "$RP_CONFIG")" ]
sed 's/proto-dst 443/proto-dst 80/' "$RP_CONFIG" > "$tmp/changed"
mv "$tmp/changed" "$RP_CONFIG"
bad rp_exact
echo 'return module fixture checks passed'
