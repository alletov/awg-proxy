#!/usr/bin/env bash
set -Eeuo pipefail
cd "$(dirname "$0")/.."
tmp=$(mktemp -d)
trap 'rm -rf -- "$tmp"' EXIT
printf 'passwd: files\nhosts: resolve files dns\n' > "$tmp/host-nss"
sed -e 's|/etc/systemd/system|$tmp|g' -e 's|/usr/local/lib/awgproxy|$tmp|g' \
    -e 's|/etc/danted.conf|$tmp/danted.conf|g' \
    -e 's/\$AWGPROXY_DIR/\$tmp/g' \
    -e 's|/etc/nsswitch.conf >|"$tmp/host-nss" >|' lib/render.sh > "$tmp/render.sh"
source lib/common.sh
source "$tmp/render.sh"
ENABLE_SOCKS=1 ENABLE_DNS=1 LAN_IP=192.168.88.27 LAN_IF=ens18 TCP_MSS=1240
VPN_CLIENT_NETWORKS=10.0.0.0/8,172.16.0.0/12,192.168.0.0/16
SERVICE_CLIENT_NETWORKS=$VPN_CLIENT_NETWORKS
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
GEOIP_COUNTRIES=RU
geoip_cache() { echo "$tmp/ru"; }
echo '203.0.113.0/24' > "$tmp/ru"
render_socks_routing
render_firewall
render_dante
grep -q '^BindReadOnlyPaths=.*:/etc/resolv.conf$' "$dir/awgproxy.conf"
grep -q '^BindReadOnlyPaths=.*:/etc/nsswitch.conf$' "$dir/awgproxy.conf"
grep -q 'oifname != "awg0".*dport 53 counter reject' "$tmp/nftables.conf"
grep -q 'set geoip_lan' "$tmp/nftables.conf"
grep -Fxq 'external: 192.168.88.27' "$tmp/danted.conf"
grep -Fxq 'external.rotation: route' "$tmp/danted.conf"
ENABLE_SOCKS=0
render_firewall
if grep -q socks_dns "$tmp/nftables.conf"; then
  exit 1
fi
