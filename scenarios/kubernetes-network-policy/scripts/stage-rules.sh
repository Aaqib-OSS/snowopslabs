#!/bin/sh
# Starts the bank's servers outside the cluster and writes the rules into the
# ConfigMap rules. Safe to run again: it takes out an earlier run's policies.
set -eu
. "$(dirname "$0")/_rules.sh"

"$(dirname "$0")/unstage-rules.sh" >/dev/null
for policy in $(kubectl -n "$SHOP" get networkpolicies -o name); do
  case "$policy" in */ops-metrics) ;; *) kubectl -n "$SHOP" delete "$policy" >/dev/null ;; esac
done

# A node's name is its container's name. The network is the one that gave the
# node the address Kubernetes knows it by.
node=$(kubectl get nodes -o jsonpath='{.items[0].metadata.name} {.items[0].status.addresses[?(@.type=="InternalIP")].address}' | cut -d' ' -f1,2)
network=$(docker inspect -f '{{range $name, $net := .NetworkSettings.Networks}}{{println $name $net.IPAddress}}{{end}}' "${node% *}" |
  awk -v ip="${node#* }" '$2 == ip { print $1 }')
[ -n "$network" ] || fail "the Docker network of node ${node% *} was not found."
subnet=$(docker network inspect "$network" -f '{{range .IPAM.Config}}{{println .Subnet}}{{end}}' | grep -v : | head -1)
[ -n "$subnet" ] || fail "the Docker network $network has no IPv4 subnet."

for server in 1 2 retired; do
  docker run -d --name "$BANK-$server" --hostname "bank-$server" --label "snowops.net/lab=${CLUSTER_NAME:-snowops}" \
    --network "$network" --restart unless-stopped \
    registry.k8s.io/e2e-test-images/agnhost:2.53 netexec --http-port=8443 --udp-port=-1 >/dev/null
done
address() { docker inspect -f "{{(index .NetworkSettings.Networks \"$network\").IPAddress}}" "$BANK-$1"; }
retired=$(address retired)
[ -n "$retired" ] || fail "the bank's servers did not start." "Look: docker logs $BANK-retired"

rules="1. Nothing goes in or out of a shop pod unless a rule below says so. Looking up names still works.
2. Anyone, from anywhere, may call web on port 8080.
3. web calls api on port 8080.
4. api calls db on port 5432.
5. The pod scraper in $OPS reads port 9100 of every shop pod. No other pod of that team reaches anything.
6. api calls any server in the bank's network $subnet on port 8443, but not $retired, which is retired."
kubectl -n "$SHOP" create configmap rules --from-literal=rules="$rules" \
  --from-literal=bank-network="$subnet" \
  --from-literal=bank-servers="$(address 1) $(address 2)" \
  --from-literal=retired-ip="$retired" \
  --dry-run=client -o yaml | kubectl apply -f - >/dev/null
for workload in "$SHOP/web" "$SHOP/api" "$SHOP/db" "$OPS/scraper" "$OPS/toolbox" "$PARTNER/scraper"; do
  kubectl -n "${workload%/*}" rollout status "deployment/${workload#*/}" --timeout=180s
done
echo "The rules: kubectl -n $SHOP get configmap rules -o jsonpath='{.data.rules}'"
