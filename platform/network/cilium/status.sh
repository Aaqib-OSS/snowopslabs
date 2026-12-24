#!/usr/bin/env bash
set -euo pipefail

NAMESPACE="kube-system"

echo "=== Cilium Status ==="
echo ""

if [ -z "$(kubectl -n "$NAMESPACE" get daemonset cilium -o name 2>/dev/null || true)" ]; then
  echo "Cilium is not installed (no DaemonSet cilium in $NAMESPACE)"
  exit 0
fi

echo "Agents, Envoy, operator and Hubble relay:"
kubectl -n "$NAMESPACE" get daemonset/cilium daemonset/cilium-envoy deployment/cilium-operator deployment/hubble-relay 2>/dev/null || true
echo ""

echo "What an agent reports:"
kubectl -n "$NAMESPACE" exec daemonset/cilium -c cilium-agent -- cilium-dbg status 2>/dev/null |
  grep -E '^(Kubernetes|KubeProxyReplacement|Cilium|IPAM|Masquerading|Encryption|Hubble|Cluster health):' ||
  echo "  No agent answered"
echo ""

echo "Policies:"
kubectl get ciliumnetworkpolicies,ciliumclusterwidenetworkpolicies --all-namespaces 2>/dev/null || echo "  None"
