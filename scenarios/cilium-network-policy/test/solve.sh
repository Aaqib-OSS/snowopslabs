#!/bin/sh
# The policies a learner writes, for the cluster suite: close the namespace,
# let the storefront read orders, then allow the call Hubble shows being dropped.
set -eu
. "$PROJECT_ROOT/src/test/cluster/solve-lib.sh"
ns=np-shop

for deploy in orders storefront stock-sync; do
  kubectl -n "$ns" rollout status "deployment/$deploy" --timeout=180s
done
kubectl -n np-other rollout status deployment/crawler --timeout=180s

render cilium-network-policy manifests/default-deny.yaml | kubectl apply -f -
render cilium-network-policy manifests/storefront-reads-orders.yaml | kubectl apply -f -

relay=$(kubectl -n kube-system get svc hubble-relay -o 'jsonpath={.spec.clusterIP}')
sync_dropped() {
  kubectl -n kube-system exec daemonset/cilium -c cilium-agent -- \
    hubble observe --server "$relay:80" --namespace "$ns" --verdict DROPPED --last 50 2>/dev/null |
    grep -q 'stock-sync.*orders.*:9090'
}
wait_until 120 "Hubble showing the dropped stock sync" sync_dropped

kubectl apply -f - <<'YAML'
apiVersion: cilium.io/v2
kind: CiliumNetworkPolicy
metadata:
  name: stock-sync-egress
  namespace: np-shop
spec:
  endpointSelector:
    matchLabels:
      app: stock-sync
  egress:
    - toEndpoints:
        - matchLabels:
            app: orders
      toPorts:
        - ports:
            - port: "9090"
              protocol: TCP
---
apiVersion: cilium.io/v2
kind: CiliumNetworkPolicy
metadata:
  name: orders-stock-feed
  namespace: np-shop
spec:
  endpointSelector:
    matchLabels:
      app: orders
  ingress:
    - fromEndpoints:
        - matchLabels:
            app: stock-sync
      toPorts:
        - ports:
            - port: "9090"
              protocol: TCP
YAML
