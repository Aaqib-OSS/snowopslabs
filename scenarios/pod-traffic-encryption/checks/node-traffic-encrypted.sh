#!/bin/sh
# The same for host-network pods, whose traffic goes out under the node's own IP.
set -eu
. "$(dirname "$0")/_wire.sh"

need_two_nodes backup-agent vault
need_answers backup-agent
capture NODE-SECRET-9031
[ "$(count marker)" = 0 ] || fail "the backup agent's header is readable on $NODE's network ($(count marker) times in 8 seconds)." \
  "Pod encryption covers pod IPs only, and a host-network pod uses the node's. Add encryption.nodeEncryption=true to the release."
[ "$(count wireguard)" -gt 0 ] || fail "the header is not readable, but there is no WireGuard traffic (UDP 51871) on $NODE either." \
  "See what the agents report: kubectl -n kube-system exec ds/cilium -c cilium-agent -- cilium-dbg encrypt status"
echo "OK: the backup agent's header is not readable on $NODE's network"
