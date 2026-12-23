#!/bin/sh
# Gives CoreDNS the company's zone and the old name, then lowers the
# exporter's ndots.
set -eu
. "$PROJECT_ROOT/src/test/cluster/solve-lib.sh"
ns=dns-lab

for deploy in corp-dns orders billing exporter; do
  kubectl -n "$ns" rollout status "deployment/$deploy" --timeout=180s
done
ip=$(kubectl -n "$ns" get service corp-dns -o 'jsonpath={.spec.clusterIP}')
render cluster-dns-routing manifests/coredns-corefile.yaml | sed "s/<corp-dns-ip>/$ip/" |
  kubectl apply --server-side --force-conflicts -f -
kubectl -n kube-system rollout restart deployment/coredns
kubectl -n kube-system rollout status deployment/coredns --timeout=180s
kubectl -n "$ns" patch deployment exporter --patch "$(render cluster-dns-routing manifests/exporter-dns.yaml)"
kubectl -n "$ns" rollout status deployment/exporter --timeout=180s
