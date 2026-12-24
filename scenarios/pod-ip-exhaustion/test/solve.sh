#!/bin/sh
# The learner's way to the new address plan, for the cluster suite: change
# Cilium's values, then move the nodes one at a time.
set -eu
. "$PROJECT_ROOT/src/test/cluster/solve-lib.sh"

version=$(sed -n 's/^CILIUM_CHART_VERSION=//p' "$PROJECT_ROOT/config/versions.env")
render pod-ip-exhaustion manifests/cilium-values.yaml |
  helm upgrade cilium cilium --repo https://helm.cilium.io --version "$version" -n kube-system --reuse-values -f - >/dev/null
kubectl -n kube-system rollout restart deployment/cilium-operator
kubectl -n kube-system rollout status deployment/cilium-operator --timeout=180s

has_new_block() { kubectl get ciliumnode "$1" -o 'jsonpath={.spec.ipam.podCIDRs[0]}' 2>/dev/null | grep -q '^10\.61\.'; }
for node in $(kubectl get nodes -o 'jsonpath={.items[*].metadata.name}'); do
  kubectl delete ciliumnode "$node"
  kubectl -n kube-system delete pod -l k8s-app=cilium --field-selector "spec.nodeName=$node"
  wait_until 120 "$node getting a block of the new range" has_new_block "$node"
  kubectl -n kube-system rollout status daemonset/cilium --timeout=180s
  # Its pods with an address of the old range start again.
  kubectl get pods -A --field-selector "spec.nodeName=$node" --no-headers \
    -o custom-columns=NS:.metadata.namespace,NAME:.metadata.name,IP:.status.podIP | grep ' 10\.60\.' |
    while read -r ns pod _ip; do kubectl -n "$ns" delete pod "$pod" --wait=false </dev/null; done
done
kubectl -n kube-system rollout status deployment/coredns --timeout=180s
kubectl -n ip-lab rollout status deployment/web --timeout=300s
