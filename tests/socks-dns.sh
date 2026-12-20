#!/usr/bin/env bash
set -Eeuo pipefail
cd "$(dirname "$0")/.."
tmp=$(mktemp -d)
trap 'rm -rf -- "$tmp"' EXIT
printf 'passwd: files\nhosts: resolve files dns\n' > "$tmp/host-nss"
sed -e 's|/etc/systemd/system|$tmp|g' -e 's|/usr/local/lib/awgproxy|$tmp|g' \
    -e 's/\$AWGPROXY_DIR/\$tmp/g' \
    -e 's|/etc/nsswitch.conf >|"$tmp/host-nss" >|' lib/render.sh > "$tmp/render.sh"
source lib/common.sh
source "$tmp/render.sh"
ENABLE_SOCKS=1 LAN_IP=192.168.1.2 LAN_IF=eth0 TCP_MSS=1320
VPN_CLIENT_NETWORKS=192.168.1.0/24 SERVICE_CLIENT_NETWORKS=192.168.1.0/24
dir=$tmp/danted.service.d
SOCKS_ROUTING_MODE=tunnel
render_socks_routing
render_firewall
grep -q '^BindReadOnlyPaths=.*:/etc/resolv.conf$' "$dir/awgproxy.conf"
grep -qx 'hosts: files dns' "$dir/nsswitch.conf"
[[ $(grep -c '^hosts:' "$dir/nsswitch.conf") == 1 ]]
grep -qx 'passwd: files' "$dir/nsswitch.conf"
grep -qx 'nameserver 1.1.1.1' "$dir/resolv.conf"
grep -q 'oifname != "awg0".*dport 53 counter reject' "$tmp/nftables.conf"
SOCKS_ROUTING_MODE=routes
render_socks_routing
render_firewall
if grep -q BindReadOnlyPaths "$dir/awgproxy.conf" || grep -q socks_dns "$tmp/nftables.conf"; then
  exit 1
fi
