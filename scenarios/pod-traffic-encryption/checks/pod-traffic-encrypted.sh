#!/bin/sh
# The teller's header crosses to the ledger's node, and a capture on the wire
# holds WireGuard packets and not the header.
set -eu
. "$(dirname "$0")/_wire.sh"

need_two_nodes teller ledger
need_answers teller
capture POD-SECRET-4417
[ "$(count marker)" = 0 ] || fail "the teller's account header is readable on $NODE's network ($(count marker) times in 8 seconds)." \
  "Turn on WireGuard in Cilium: see command 3 in labctl scenario info pod-traffic-encryption"
[ "$(count wireguard)" -gt 0 ] || fail "the header is not readable, but there is no WireGuard traffic (UDP 51871) on $NODE either." \
  "Something else keeps the call off the wire. See what the agents report: kubectl -n kube-system exec ds/cilium -c cilium-agent -- cilium-dbg encrypt status"
echo "OK: $(count wireguard) WireGuard packets on $NODE in 8 seconds, and the teller's header in none of them"
