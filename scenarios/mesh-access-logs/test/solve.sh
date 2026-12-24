#!/bin/sh
# The learner's way through the three failures, for the cluster suite.
set -eu
. "$PROJECT_ROOT/src/test/cluster/solve-lib.sh"
ns=log-shop

render mesh-access-logs manifests/access-logs.yaml | kubectl apply -f -
kubectl -n "$ns" patch destinationrule search --type json \
  -p '[{"op":"replace","path":"/spec/subsets/0/labels/version","value":"v1"}]'
kubectl -n "$ns" patch virtualservice reports --type json \
  -p '[{"op":"replace","path":"/spec/http/0/timeout","value":"3s"}]'
kubectl -n "$ns" patch destinationrule invoices --type merge \
  -p '{"spec":{"trafficPolicy":{"tls":{"mode":"ISTIO_MUTUAL"}}}}'
answers() { kubectl -n "$ns" exec deploy/storefront -c app -- curl -sf -m 5 -o /dev/null "http://$1:8080/hostname"; }
wait_until 60 "search answering" answers search
wait_until 60 "invoices answering" answers invoices
