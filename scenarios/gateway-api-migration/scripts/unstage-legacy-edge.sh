#!/bin/sh
# Remove what stage-legacy-edge.sh made, and the Gateway API objects the learner
# applied from the snippets: a snippet belongs to no component, so nothing else
# removes them. Gateways go first, while the controller still runs, so it tears
# down the Envoy proxy it made for them.
set -eu

NS=gw-shop

kubectl -n "$NS" delete httproute,gateway --all --ignore-not-found --timeout=60s >/dev/null 2>&1 || true
kubectl -n gw-ops delete referencegrant --all --ignore-not-found >/dev/null 2>&1 || true
kubectl -n "$NS" delete certificate shop-tls --ignore-not-found >/dev/null 2>&1 || true
kubectl -n "$NS" delete secret shop-tls --ignore-not-found >/dev/null 2>&1 || true
kubectl -n "$NS" delete ingress shop --ignore-not-found
kubectl -n "$NS" delete middlewares.traefik.io strip-shop --ignore-not-found >/dev/null 2>&1 || true
kubectl -n "$NS" delete configmap shop-edge --ignore-not-found

echo "The shop edge and the Gateway API objects applied for it are removed."
