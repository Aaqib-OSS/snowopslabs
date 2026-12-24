#!/usr/bin/env bash
set -euo pipefail

# Remove Cilium and its CRDs. Idempotent. Every pod on the cluster loses its
# network until another plugin, or Cilium again, is installed.

NAMESPACE="kube-system"
RELEASE="cilium"

echo "Uninstalling Cilium..."

if helm status "$RELEASE" -n "$NAMESPACE" >/dev/null 2>&1; then
  helm uninstall "$RELEASE" -n "$NAMESPACE"
fi

# The operator creates the CRDs, not the chart, so helm uninstall leaves them.
{ kubectl get crd -o name 2>/dev/null || true; } | { grep -E '\.cilium\.io$' || true; } |
  while read -r crd; do
    kubectl delete "$crd" --ignore-not-found --timeout=60s || true
  done

echo ""
echo "Cilium uninstalled. Pods have no network until a plugin is installed:"
echo "  labctl platform up network/cilium"
