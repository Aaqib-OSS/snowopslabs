#!/bin/sh
# Every node owns a /25 out of 10.60.0.0/16, and the running pods have
# addresses from the block of the node they are on.
set -eu
. "$(dirname "$0")/_net.sh"

blocks=$(kubectl get ciliumnodes -o jsonpath='{range .items[*]}{.metadata.name}{" "}{.spec.ipam.podCIDRs[*]}{"\n"}{end}' 2>/dev/null) || blocks=""
[ -n "$blocks" ] || fail "no node has a block of pod addresses from Cilium." "Look: kubectl get ciliumnodes"
wrong=$(printf '%s\n' "$blocks" | awk 'NF < 2 || $2 !~ /^10\.60\.[0-9]+\.(0|128)\/25$/')
[ -z "$wrong" ] || fail "these nodes hold a block that is not a /25 of 10.60.0.0/16:" "$wrong" \
  "Set ipam.operator.clusterPoolIPv4PodCIDRList and clusterPoolIPv4MaskSize." \
  "A node keeps the block it already has. Uninstall the release, delete the ciliumnodes and install again."

pods=$(kubectl -n "$NS" get pods -o jsonpath='{range .items[*]}{.metadata.name}{" "}{.spec.nodeName}{" "}{.status.podIP}{"\n"}{end}')
outside=$(printf '%s\n--\n%s\n' "$blocks" "$pods" | awk '
  $1 == "--" { pods = 1; next }
  !pods { split($2, c, "/"); split(c[1], o, "."); block[$1] = o[3] ":" (o[4] >= 128); next }
  NF { split($3, o, "."); if (NF < 3 || o[1] "." o[2] != "10.60" || o[3] ":" (o[4] >= 128) != block[$2]) print }')
[ -z "$outside" ] || fail "these pods have no address from their node's block:" "$outside" \
  "A pod keeps the address it started with. Delete it and it gets a new one."
echo "OK: every node holds a /25 of 10.60.0.0/16 and its pods use it"
