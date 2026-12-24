#!/bin/sh
# Tracing on, the chain of headers repaired, the injected delay taken out, for
# the cluster suite.
set -eu
. "$PROJECT_ROOT/src/test/cluster/solve-lib.sh"
ns=trace-shop

render trace-slow-hop manifests/tracing.yaml | kubectl apply -f -
kubectl -n "$ns" set env deployment/pricing HAND_ON_HEADERS="x-request-id traceparent tracestate"
kubectl -n "$ns" rollout status deployment/pricing --timeout=120s
kubectl -n "$ns" patch virtualservice rates --type json -p '[{"op":"remove","path":"/spec/http/0/fault"}]'
whole_trace() { kubectl -n "$ns" exec deploy/customers -- python3 /code/show_trace.py | grep -q "rates answers"; }
wait_until 90 "a trace that reaches rates" whole_trace
