#!/bin/sh
# Starts from an open namespace: removes policies left from an earlier run.
set -eu
kubectl -n np-shop delete ciliumnetworkpolicies,networkpolicies --all --ignore-not-found
for deploy in orders storefront stock-sync; do
  kubectl -n np-shop rollout status "deployment/$deploy" --timeout=180s
done
echo "np-shop has no network policy: every pod can reach every other."
