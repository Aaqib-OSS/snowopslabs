#!/bin/sh
# Connects the lab's cluster to the west one, then shares stock and catalog.
set -eu
. "$PROJECT_ROOT/src/test/cluster/solve-lib.sh"
ns=mesh-shop

for deploy in web catalog; do
  kubectl -n "$ns" rollout status "deployment/$deploy" --timeout=180s
done
version=$(sed -n 's/^CILIUM_CHART_VERSION=//p' "$PROJECT_ROOT/config/versions.env")
ip=$(kubectl -n "$ns" get configmap west-brief -o 'jsonpath={.data.west-ip}')
render service-across-clusters manifests/clustermesh-values.yaml | sed "s/<west-ip>/$ip/" |
  helm upgrade cilium cilium --repo https://helm.cilium.io --version "$version" -n kube-system --reuse-values -f - >/dev/null
kubectl -n kube-system rollout status daemonset/cilium --timeout=300s
kubectl -n kube-system rollout status deployment/clustermesh-apiserver --timeout=240s

kubectl -n "$ns" annotate service stock catalog service.cilium.io/global=true --overwrite
kubectl -n "$ns" annotate service catalog service.cilium.io/affinity=local --overwrite
from_west() { kubectl -n "$ns" exec deploy/web -- curl -s -m 3 http://stock/hostname | grep -q '^stock-'; }
wait_until 180 "stock answering from the west cluster" from_west
