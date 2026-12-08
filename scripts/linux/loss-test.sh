#!/bin/sh
set -eu
# Inject controlled random outbound UDP packet loss on the relay port only,
# without replacing the physical interface root qdisc.
duration="${1:-125}"
port="${2:-51880}"
dev="${3:-$(ip -4 route show default | awk '{print $5; exit}')}"
dev="${dev:-eth0}"
pref="$port"
added=0

if ! tc qdisc show dev "$dev" | grep -q 'qdisc clsact'; then
  tc qdisc add dev "$dev" clsact
  added=1
fi
if tc filter show dev "$dev" egress pref "$pref" | grep -q filter; then
  echo "Filter pref $pref already exists on $dev" >&2
  exit 1
fi

cleanup() {
  tc filter del dev "$dev" egress protocol ip pref "$pref" || true
  if [ "$added" = 1 ] && [ -z "$(tc filter show dev "$dev" ingress)" ] && [ -z "$(tc filter show dev "$dev" egress)" ]; then
    tc qdisc del dev "$dev" clsact
  fi
}
trap cleanup EXIT
trap 'exit 1' HUP INT TERM

tc filter add dev "$dev" egress protocol ip pref "$pref" flower ip_proto udp src_port "$port" action gact pass random netrand drop 15
echo "1/15 random outbound UDP loss active on ${dev} port ${port} for ${duration}s"
sleep "$duration"
tc -s filter show dev "$dev" egress pref "$pref"
