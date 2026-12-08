#!/bin/sh
set -eu

NFT_TEMPLATE="${NFT_TEMPLATE:-/etc/link-steady/link-steady.nft}"
WAN_IF="${WAN_IF:-$(ip -4 route show default | awk '{print $5; exit}')}"
WAN_IF="${WAN_IF:-eth0}"

case "${1:-}" in
up)
  ip tuntap add dev tun-linksteady mode tun
  ip addr add 10.99.0.1/24 dev tun-linksteady
  ip link set dev tun-linksteady mtu 1360 up
  sed "s/__WAN_IF__/${WAN_IF}/g" "$NFT_TEMPLATE" | nft -f -
  ;;
down)
  if nft list table inet link_steady >/dev/null 2>&1; then nft delete table inet link_steady; fi
  if ip link show tun-linksteady >/dev/null 2>&1; then ip tuntap del dev tun-linksteady mode tun; fi
  ;;
*)
  echo "Usage: $0 {up|down}" >&2
  exit 1
  ;;
esac
