#!/bin/sh
# The router outside the cluster has a BGP route to catalog's address, learned
# from the cluster, and it leads only to nodes that run a catalog pod.
set -eu
. "$(dirname "$0")/../scripts/_edge.sh"

ip=$(kubectl -n "$NS" get svc catalog -o jsonpath='{.status.loadBalancer.ingress[0].ip}' 2>/dev/null) || ip=""
[ -n "$ip" ] || fail "catalog has no external address yet." \
  "Give Cilium a pool to take one from: labctl scenario render cluster-edge-routing manifests/address-pool.yaml | kubectl apply -f -"

router true 2>/dev/null || fail "the router container $ROUTER does not run." \
  "Start the drill again: labctl scenario up cluster-edge-routing --force"
routes=$(router vtysh -c "show ip route $ip/32" 2>/dev/null) || routes=""
case "$routes" in
  *'Known via "bgp"'*) ;;
  *) fail "the router has no BGP route to catalog's address $ip." \
    "Sessions it has: docker exec $ROUTER vtysh -c 'show bgp summary'" \
    "What Cilium says: kubectl get ciliumbgpnodeconfigs -o yaml" ;;
esac

hops=$(printf '%s\n' "$routes" | sed -n 's/^ *\* *\([0-9][0-9.]*\), via .*/\1/p' | sort)
nodes=$(kubectl -n "$NS" get pods -l app=catalog --field-selector status.phase=Running \
  -o jsonpath='{range .items[*]}{.status.hostIP}{"\n"}{end}' 2>/dev/null | sort -u) || nodes=""
[ -n "$nodes" ] || fail "catalog has no running pod." "Look: kubectl -n $NS get pods"
[ "$hops" = "$nodes" ] || fail "the router sends catalog's traffic to $(echo "$hops" | tr '\n' ' ')but its pods run on $(echo "$nodes" | tr '\n' ' ')." \
  "Every node announces the address by default. With externalTrafficPolicy: Local, only a node that has a pod does."
echo "OK: the router reaches $ip over BGP, through $(echo "$hops" | tr '\n' ' ')where catalog runs"
