#!/bin/sh
# Turns on WireGuard for pods, then for nodes, as the learner does.
set -eu
ns=enc-bank

for deploy in ledger vault teller backup-agent; do
  kubectl -n "$ns" rollout status "deployment/$deploy" --timeout=180s
done

version=$(sed -n 's/^CILIUM_CHART_VERSION=//p' "$PROJECT_ROOT/config/versions.env")
upgrade() {
  helm upgrade cilium cilium --repo https://helm.cilium.io --version "$version" \
    -n kube-system --reuse-values "$@" >/dev/null
  kubectl -n kube-system rollout status daemonset/cilium --timeout=300s
}
upgrade --set encryption.enabled=true --set encryption.type=wireguard
upgrade --set encryption.nodeEncryption=true
