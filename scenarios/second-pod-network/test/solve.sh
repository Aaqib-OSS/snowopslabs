#!/bin/sh
# Defines the storage network and attaches both pods to it.
set -eu
. "$PROJECT_ROOT/src/test/cluster/solve-lib.sh"
ns=storage-lab

render second-pod-network manifests/storage-network.yaml | kubectl apply -f -
patch=$(render second-pod-network manifests/attach-store.yaml)
kubectl -n "$ns" patch deployment store --patch "$patch"
kubectl -n "$ns" patch deployment backup --patch "$(printf '%s\n' "$patch" | sed 's/10\.50\.0\.10/10.50.0.20/')"
for deploy in store backup; do
  kubectl -n "$ns" rollout status "deployment/$deploy" --timeout=180s
done
