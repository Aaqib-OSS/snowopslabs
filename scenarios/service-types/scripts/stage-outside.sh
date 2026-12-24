#!/bin/sh
# Starts the container outside the cluster and writes who calls what into the
# ConfigMap callers. Safe to run again: it takes out an earlier run's answers.
set -eu
. "$(dirname "$0")/_outside.sh"

"$(dirname "$0")/unstage-outside.sh" >/dev/null
kubectl -n "$NS" delete services,endpointslices --all >/dev/null

# The customers' addresses are the last-but-one /28 of the nodes' own network.
# Docker hands out addresses from the other end.
subnet=$(docker network inspect "$NETWORK" -f '{{range .IPAM.Config}}{{println .Subnet}}{{end}}' | grep -v : | head -1)
[ -n "$subnet" ] || fail "the Docker network $NETWORK has no IPv4 subnet."
range=$(echo "$subnet" | awk -F'[./]' '{
  n = (($1 * 256 + $2) * 256 + $3) * 256 + $4 + 2 ^ (32 - $5) - 32
  printf "%d.%d.%d.%d/28", n / 16777216, (n / 65536) % 256, (n / 256) % 256, n % 256 }')

docker run -d --name "$OUTSIDE" --hostname billing-system --label "snowops.net/lab=$CLUSTER" \
  --network "$NETWORK" --restart unless-stopped \
  registry.k8s.io/e2e-test-images/agnhost:2.53 netexec --http-port=8080 --udp-port=-1 >/dev/null
billing_ip=$(docker inspect -f "{{(index .NetworkSettings.Networks \"$NETWORK\").IPAddress}}" "$OUTSIDE")
[ -n "$billing_ip" ] || fail "the container outside the cluster did not start." "Look: docker logs $OUTSIDE"

kubectl -n "$NS" create configmap callers \
  --from-literal=1-storefront="a pod; calls http://catalog and does not care which pod answers" \
  --from-literal=2-storefront="also asks one search pod for its part of the index: http://search-0.search:8080" \
  --from-literal=3-stock-scanner="a device outside; it knows the nodes' addresses and calls port 30080 on any of them" \
  --from-literal=4-customers="outside; they call the web app on one address, port 80, from the range $range" \
  --from-literal=5-storefront="calls http://billing:8080, a system outside the cluster at $billing_ip" \
  --from-literal=customer-range="$range" \
  --from-literal=billing-ip="$billing_ip" \
  --from-literal=outside-container="$OUTSIDE" \
  --dry-run=client -o yaml | kubectl apply -f - >/dev/null
for workload in deploy/catalog deploy/stock deploy/web deploy/storefront statefulset/search; do
  kubectl -n "$NS" rollout status "$workload" --timeout=180s
done
echo "Who calls what: kubectl -n $NS get configmap callers -o yaml"
