#!/usr/bin/env bash
set -euo pipefail

NS="${TARGET_NAMESPACE:-go-api}"
DEPLOY="${TARGET_WORKLOAD:-go-api}"
FAULT="tls-cert-renewal-failed"
ENTRYPOINTS='traefik.ingress.kubernetes.io/router.entrypoints'
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
LIB="$(cd "$SCRIPT_DIR/../_lib" && pwd)"
# shellcheck source=incidents/_lib/state.sh
. "$LIB/state.sh"

# Drop the labfault-* annotations an earlier drill may have left behind.
# shellcheck source=incidents/_lib/marks.sh
. "$LIB/marks.sh"
clear_marks "$NS" "$DEPLOY"

# The page goes in every case, including when the record is lost.
MON_NS="${MONITORING_NAMESPACE:-monitoring}"
kubectl delete prometheusrule "labfault-$FAULT" labfault-silent -n "$MON_NS" --ignore-not-found 2>/dev/null || true

CERT="$(fault_state_get "$FAULT" certificate)"
if [ -z "$CERT" ]; then
  fault_state_clear "$FAULT"
  echo "No record that this fault changed anything - nothing to restore."
  echo "  If a Certificate in $NS still points at the internal-ca-issuer ClusterIssuer, repoint or delete it:"
  echo "    kubectl -n $NS get certificate"
  exit 0
fi
SECRET="$(fault_state_get "$FAULT" secret)"
BROKEN_ISSUER="$(fault_state_get "$FAULT" issuer)"
CA_SECRET="$(fault_state_get "$FAULT" ca-secret)"
ORIG_TLS="$(fault_state_get "$FAULT" orig-tls)"
ORIG_ENTRYPOINTS="$(fault_state_get "$FAULT" orig-entrypoints)"
CM_NS="cert-manager"

# Everything below was made by inject, which refuses to run over objects of
# these names, so the lab goes back to how it was before, fixed by hand or not.
echo "Restoring the ingress, then removing the certificate..."
if [ -n "$ORIG_TLS" ]; then
  kubectl -n "$NS" patch ingress "$DEPLOY" --type=merge -p "{\"spec\":{\"tls\":$ORIG_TLS}}" >/dev/null 2>&1 || true
else
  kubectl -n "$NS" patch ingress "$DEPLOY" --type=merge -p '{"spec":{"tls":null}}' >/dev/null 2>&1 || true
fi
if [ -n "$ORIG_ENTRYPOINTS" ]; then
  kubectl -n "$NS" patch ingress "$DEPLOY" --type=merge \
    -p "{\"metadata\":{\"annotations\":{\"$ENTRYPOINTS\":\"$ORIG_ENTRYPOINTS\"}}}" >/dev/null 2>&1 || true
else
  kubectl -n "$NS" patch ingress "$DEPLOY" --type=merge \
    -p "{\"metadata\":{\"annotations\":{\"$ENTRYPOINTS\":null}}}" >/dev/null 2>&1 || true
fi
kubectl -n "$NS" delete certificate "$CERT" --ignore-not-found >/dev/null 2>&1 || true
kubectl -n "$NS" delete secret "$SECRET" --ignore-not-found >/dev/null 2>&1 || true
kubectl delete clusterissuer "$BROKEN_ISSUER" --ignore-not-found >/dev/null 2>&1 || true
# The CA Secret is one a learner may have created to repair the issuer.
if [ -n "$CA_SECRET" ]; then
  kubectl -n "$CM_NS" delete secret "$CA_SECRET" --ignore-not-found >/dev/null 2>&1 || true
fi

fault_state_clear "$FAULT"
echo "Resolved."
