#!/usr/bin/env bash
set -euo pipefail

# Cilium: the cluster's network plugin, in place of kindnet and kube-proxy.
# runtimes/kind/up.sh runs it when CNI_PROVIDER=cilium; on a cluster built with
# CNI_PROVIDER=none, `labctl platform up network/cilium` does. Idempotent.
#
# Config (env, with defaults - scripts never source .env themselves):
#   CILIUM_CHART_VERSION   pinned cilium chart version (config/versions.env)
#   CLUSTER_NAME           the name Cilium knows this cluster by

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
NAMESPACE="kube-system"
RELEASE="cilium"
CHART_VERSION="${CILIUM_CHART_VERSION:-1.20.6}"
# shellcheck source=../../_lib/helm.sh
. "$(cd "$SCRIPT_DIR/../.." && pwd)/_lib/helm.sh"

# A node turns Ready only once some plugin has configured its network, so Ready
# nodes without Cilium's agents mean the cluster already has another plugin.
if [ -z "$(kubectl -n "$NAMESPACE" get daemonset cilium -o name 2>/dev/null || true)" ]; then
  ready="$(kubectl get nodes \
    -o jsonpath='{range .items[*]}{.status.conditions[?(@.type=="Ready")].status}{"\n"}{end}' 2>/dev/null || true)"
  if printf '%s\n' "$ready" | grep -qx True; then
    echo "ERROR: this cluster already has a network plugin, and a cluster runs only one." >&2
    echo "  Build a lab with Cilium instead: set PROFILE=kind and CNI_PROVIDER=cilium in .env, then 'labctl start'." >&2
    echo "  A kind lab that already exists needs a rebuild, which loses its apps: labctl reset --rebuild" >&2
    exit 1
  fi
fi

# With no kube-proxy, nothing answers on the kubernetes Service until Cilium
# runs, so its agents need the API server's own address. kubeadm publishes it.
api="$(kubectl -n kube-public get configmap cluster-info -o jsonpath='{.data.kubeconfig}' 2>/dev/null |
  sed -n 's#^ *server: https://##p' | head -n 1)"
api_args=()
if [ -n "$api" ]; then
  api_args=(--set "k8sServiceHost=${api%:*}" --set-string "k8sServicePort=${api##*:}")
fi

# Cilium accepts at most 32 characters.
cluster_name="$(printf '%.32s' "${CLUSTER_NAME:-snowops-kind}")"

echo "Installing Cilium ${CHART_VERSION} (namespace=${NAMESPACE})..."
helm_upgrade_install "$RELEASE" "$NAMESPACE" cilium \
  --repo https://helm.cilium.io \
  --version "$CHART_VERSION" \
  --namespace "$NAMESPACE" \
  -f "$SCRIPT_DIR/values.yaml" \
  --set "cluster.name=${cluster_name}" \
  ${api_args[@]+"${api_args[@]}"} \
  --timeout 5m

echo "Waiting for a Cilium agent on every node..."
kubectl -n "$NAMESPACE" rollout status daemonset/cilium --timeout=300s
kubectl -n "$NAMESPACE" rollout status deployment/cilium-operator --timeout=180s
kubectl wait --for=condition=Ready nodes --all --timeout=180s
kubectl -n "$NAMESPACE" rollout status deployment/hubble-relay --timeout=180s

echo ""
echo "Cilium installed successfully."
echo "    Agents: DaemonSet cilium in namespace '$NAMESPACE'"
echo "    What an agent reports: kubectl -n $NAMESPACE exec ds/cilium -c cilium-agent -- cilium-dbg status"
echo "    Flows across the cluster: kubectl -n $NAMESPACE exec ds/cilium -c cilium-agent -- hubble observe --last 20 \\"
echo "      --server \$(kubectl -n $NAMESPACE get svc hubble-relay -o jsonpath='{.spec.clusterIP}'):80"
if [ -n "$(kubectl -n "$NAMESPACE" get daemonset kube-proxy -o name 2>/dev/null || true)" ]; then
  echo "    kube-proxy still runs, but Cilium answers for Services now. Remove it with:"
  echo "      kubectl -n $NAMESPACE delete daemonset,configmap kube-proxy"
fi
