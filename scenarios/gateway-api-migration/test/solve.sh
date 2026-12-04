#!/bin/sh
# The migration a learner walks, for the cluster suite: build the Gateway and
# route, add TLS, split the traffic, route across namespaces with a grant, move
# the client to the Gateway, then delete the Ingress.
set -eu
. "$PROJECT_ROOT/src/test/cluster/solve-lib.sh"
ns=gw-shop

gateway_addr() {
  kubectl -n envoy-gateway-system get svc \
    -l "gateway.envoyproxy.io/owning-gateway-name=shop,gateway.envoyproxy.io/owning-gateway-namespace=$ns" \
    -o 'jsonpath={.items[0].spec.clusterIP}'
}

# route_resolved succeeds when every HTTPRoute condition ResolvedRefs reads True.
route_resolved() {
  states=$(kubectl -n "$ns" get httproute \
    -o 'jsonpath={range .items[*].status.parents[*].conditions[?(@.type=="ResolvedRefs")]}{.status}{"\n"}{end}')
  [ -n "$states" ] && ! printf '%s\n' "$states" | grep -qv True
}

for deploy in shop-v1 shop-v2 shop-edge-client; do
  kubectl -n "$ns" rollout status "deployment/$deploy" --timeout=180s
done
kubectl -n gw-ops rollout status deployment/ops-report --timeout=180s

render gateway-api-migration manifests/gateway.yaml | kubectl apply -f -
kubectl -n "$ns" wait gateway/shop --for=condition=Programmed --timeout=180s

render gateway-api-migration manifests/tls-certificate.yaml | kubectl apply -f -
kubectl -n "$ns" wait certificate/shop-tls --for=condition=Ready --timeout=180s
render gateway-api-migration manifests/gateway-tls.yaml | kubectl apply -f -
kubectl -n "$ns" wait gateway/shop --for=condition=Programmed --timeout=180s

render gateway-api-migration manifests/canary-route.yaml | kubectl apply -f -

render gateway-api-migration manifests/ops-route.yaml | kubectl apply -f -
render gateway-api-migration manifests/reference-grant.yaml | kubectl apply -f -
wait_until 120 "every route reference resolving" route_resolved

# Moving the client is the cut-over, so it waits until the Gateway has an address.
addr=$(gateway_addr)
kubectl -n "$ns" set env deployment/shop-edge-client EDGE=gateway "GATEWAY_ADDR=$addr"
kubectl -n "$ns" rollout status deployment/shop-edge-client --timeout=180s
wait_until 180 "the client sending to the Gateway" \
  at_least 'sum(rate(k6_http_reqs_total{client="shop-edge",edge="gateway"}[1m]))' 1

kubectl -n "$ns" delete ingress shop
