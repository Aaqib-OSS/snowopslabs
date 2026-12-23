#!/bin/sh
# Keeps the cluster's CoreDNS configuration in dns-lab, so teardown can put it
# back, and starts from that original when an earlier run changed it.
set -eu

for deploy in $(kubectl -n dns-lab get deployments -o jsonpath='{.items[*].metadata.name}'); do
  kubectl -n dns-lab rollout status "deployment/$deploy" --timeout=180s
done

if kubectl -n dns-lab get configmap corefile-original >/dev/null 2>&1; then
  "$(dirname "$0")/restore-corefile.sh"
  exit 0
fi
corefile=$(kubectl -n kube-system get configmap coredns -o jsonpath='{.data.Corefile}')
[ -n "$corefile" ] || {
  echo "configmap/coredns in kube-system holds no Corefile, so this cluster's DNS is not the CoreDNS this drill edits." >&2
  exit 1
}
kubectl -n dns-lab create configmap corefile-original --from-literal=Corefile="$corefile" >/dev/null
echo "Kept a copy of the CoreDNS configuration in configmap/corefile-original."
