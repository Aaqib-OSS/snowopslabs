#!/bin/sh
# The learner's way through both directions, for the cluster suite: send
# checkout out through the node the partner allows, then give catalog an
# address, announce it to the router and keep the caller's address.
set -eu
. "$PROJECT_ROOT/src/test/cluster/solve-lib.sh"
ns=edge-shop

brief() { kubectl -n "$ns" get configmap network-brief -o "jsonpath={.data.$1}"; }
for deploy in checkout catalog; do
  kubectl -n "$ns" rollout status "deployment/$deploy" --timeout=180s
done

allowed=$(brief partner-allows)
node=$(kubectl get nodes -o 'jsonpath={range .items[*]}{.metadata.name}{" "}{.status.addresses[?(@.type=="InternalIP")].address}{"\n"}{end}' |
  awk -v ip="$allowed" '{ for (i = 2; i <= NF; i++) if ($i == ip) print $1 }')
kubectl label node "$node" snowops.net/egress=true --overwrite
render cluster-edge-routing manifests/egress-gateway.yaml | sed "s/<partner-ip>/$(brief partner-ip)/" | kubectl apply -f -
let_in() { kubectl -n "$ns" exec deploy/checkout -- curl -s -m 3 "$(brief partner-url)" | grep -q "^welcome $allowed"; }
wait_until 90 "the partner letting checkout in" let_in

render cluster-edge-routing manifests/address-pool.yaml | kubectl apply -f -
render cluster-edge-routing manifests/bgp.yaml | sed "s/<router-ip>/$(brief router-ip)/" | kubectl apply -f -
kubectl -n "$ns" patch service catalog -p '{"spec":{"externalTrafficPolicy":"Local"}}'
routed() { docker exec "$(brief router-container)" vtysh -c 'show ip route bgp' | grep -q '192\.0\.2\.'; }
wait_until 120 "the router learning catalog's address" routed
