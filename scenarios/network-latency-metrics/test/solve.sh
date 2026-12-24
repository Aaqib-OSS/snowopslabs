#!/bin/sh
# The learner's way through both faults, for the cluster suite: measure, see
# both alerts fire, fix both, see them clear.
set -eu
. "$PROJECT_ROOT/src/test/cluster/solve-lib.sh"
ns=lat-shop

render network-latency-metrics manifests/http-visibility.yaml | kubectl apply -f -
render network-latency-metrics manifests/alerts.yaml | kubectl apply -f -
firing() { at_least "count(ALERTS{alertname=\"$1\",destination_app=\"$2\",alertstate=\"firing\"})" 1; }
wait_until 300 "the alert for the slow path to stock" firing NetworkPathSlow stock
wait_until 120 "the alert for the drops at coupons" firing NetworkDrops coupons

slow=$(kubectl -n "$ns" get pods -l app=stock -o 'jsonpath={.items[0].spec.nodeName}')
kubectl cordon "$slow"
kubectl -n "$ns" delete pod -l app=stock
kubectl -n "$ns" rollout status deployment/stock --timeout=180s
kubectl -n "$ns" patch ciliumnetworkpolicy coupons-callers --type json \
  -p '[{"op":"replace","path":"/spec/ingress/0/toPorts/0/ports/0/port","value":"8080"}]'
