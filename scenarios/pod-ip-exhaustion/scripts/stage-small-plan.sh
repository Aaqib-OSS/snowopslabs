#!/bin/sh
# Installs Cilium with the address plan the cluster was built with, a /28 for
# each node. Works only on a cluster without a network plugin; it takes out the
# one an earlier run of this drill installed.
set -eu
. "$(dirname "$0")/_plugin.sh"

ready=$(kubectl get nodes -o jsonpath='{range .items[*]}{.status.conditions[?(@.type=="Ready")].status}{"\n"}{end}' | grep -cx True || true)
if [ "$ready" -gt 0 ]; then
  kubectl get namespace "$NS" >/dev/null 2>&1 ||
    fail "this cluster already has a network plugin, and this drill brings its own." \
      "Set PROFILE=kind, CNI_PROVIDER=none and AGENTS=2 in .env, then: labctl reset --rebuild" \
      "A rebuild removes the apps and scenarios of this lab. To keep them, set another CLUSTER_NAME as well and run: labctl start"
  remove_plugin
fi

version=$(sed -n 's/^CILIUM_CHART_VERSION=//p' "$(dirname "$0")/../../../config/versions.env")
api=$(kubectl get nodes -l node-role.kubernetes.io/control-plane -o jsonpath='{.items[0].status.addresses[?(@.type=="InternalIP")].address}')
helm install cilium cilium --repo https://helm.cilium.io --version "$version" -n kube-system \
  --set k8sServiceHost="$api" --set k8sServicePort=6443 --set operator.replicas=1 \
  --set ipam.mode=cluster-pool \
  --set 'ipam.operator.clusterPoolIPv4PodCIDRList={10.60.0.0/26}' \
  --set ipam.operator.clusterPoolIPv4MaskSize=28 >/dev/null
kubectl wait --for=condition=Ready nodes --all --timeout=300s
kubectl -n kube-system rollout status deployment/coredns --timeout=180s
