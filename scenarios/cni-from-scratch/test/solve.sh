#!/bin/sh
# Installs Cilium as network-brief asks, then removes kube-proxy and its rules.
set -eu
. "$PROJECT_ROOT/src/test/cluster/solve-lib.sh"

version=$(sed -n 's/^CILIUM_CHART_VERSION=//p' "$PROJECT_ROOT/config/versions.env")
api=$(kubectl get nodes -l node-role.kubernetes.io/control-plane -o 'jsonpath={.items[0].status.addresses[?(@.type=="InternalIP")].address}')
values=$(render cni-from-scratch manifests/cilium-values.yaml)
printf '%s\n' "$values" | sed "s/<api-server-host>/$api/" |
  helm install cilium cilium --repo https://helm.cilium.io --version "$version" -n kube-system -f - >/dev/null
kubectl -n kube-system rollout status daemonset/cilium --timeout=300s
kubectl wait --for=condition=Ready nodes --all --timeout=180s

kubectl -n kube-system delete daemonset,configmap kube-proxy
for node in $(kubectl get nodes -o 'jsonpath={.items[*].metadata.name}'); do
  docker exec "$node" sh -c 'iptables-save | grep -v KUBE- | iptables-restore'
done
for deploy in web client; do
  kubectl -n net-lab rollout status "deployment/$deploy" --timeout=180s
done
