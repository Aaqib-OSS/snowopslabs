#!/bin/sh
# A request from outside reaches catalog, and catalog sees the caller's own
# address instead of a node's.
set -eu
. "$(dirname "$0")/../scripts/_edge.sh"

ip=$(kubectl -n "$NS" get svc catalog -o jsonpath='{.status.loadBalancer.ingress[0].ip}' 2>/dev/null) || ip=""
[ -n "$ip" ] || fail "catalog has no external address yet." \
  "Give Cilium a pool to take one from: labctl scenario render cluster-edge-routing manifests/address-pool.yaml | kubectl apply -f -"
policy=$(kubectl -n "$NS" get svc catalog -o jsonpath='{.spec.externalTrafficPolicy}' 2>/dev/null) || policy=""
caller=$(container_ip "$ROUTER")
[ -n "$caller" ] || fail "the router container $ROUTER does not run." \
  "Start the drill again: labctl scenario up cluster-edge-routing --force"

seen=$(router wget -q -T 5 -O - "http://$ip/clientip" 2>/dev/null) || seen=""
[ -n "$seen" ] || fail "a request from the router to http://$ip/ got no answer." \
  "Does it have a route? docker exec $ROUTER vtysh -c 'show ip route bgp'"
[ "${seen%:*}" = "$caller" ] || fail "catalog saw ${seen%:*}, not the caller's address $caller." \
  "A node passed the request on and put its own address on it. Set externalTrafficPolicy: Local on the Service."
[ "$policy" = Local ] || fail "catalog saw the caller's address by luck: the request landed on the node its pod runs on." \
  "Make it hold for every request: kubectl -n $NS patch svc catalog -p '{\"spec\":{\"externalTrafficPolicy\":\"Local\"}}'"
echo "OK: catalog answers on $ip and sees the caller as $caller"
