#!/bin/sh
# Puts CoreDNS back to the configuration kept when the scenario started.
set -eu

original=$(kubectl -n dns-lab get configmap corefile-original -o jsonpath='{.data.Corefile}' 2>/dev/null) || original=""
if [ -z "$original" ]; then
  echo "No CoreDNS configuration was kept, so there is nothing to put back."
  exit 0
fi
kubectl -n kube-system create configmap coredns --from-literal=Corefile="$original" --dry-run=client -o yaml |
  kubectl apply --server-side --force-conflicts -f - >/dev/null
kubectl -n kube-system rollout restart deployment/coredns >/dev/null
kubectl -n kube-system rollout status deployment/coredns --timeout=120s >/dev/null
echo "CoreDNS is back to its original configuration."
