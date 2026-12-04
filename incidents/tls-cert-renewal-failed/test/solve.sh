#!/bin/sh
# The hand fix from solution.md, for the cluster suite: point the Certificate
# back at the working issuer, drop the request the broken one left, and wait
# for cert-manager to sign a new certificate.
set -eu
cert="$WORKLOAD_NAME-tls"
kubectl -n "$WORKLOAD_NAMESPACE" patch certificate "$cert" --type=merge -p \
  '{"spec":{"issuerRef":{"name":"lab-ca-issuer","kind":"ClusterIssuer","group":"cert-manager.io"}}}'
for request in $(kubectl -n "$WORKLOAD_NAMESPACE" get certificaterequest \
  -o 'jsonpath={range .items[?(@.spec.issuerRef.name=="internal-ca-issuer")]}{.metadata.name}{"\n"}{end}'); do
  kubectl -n "$WORKLOAD_NAMESPACE" delete certificaterequest "$request" --ignore-not-found
done
kubectl -n "$WORKLOAD_NAMESPACE" wait --for=condition=Ready "certificate/$cert" --timeout=180s
