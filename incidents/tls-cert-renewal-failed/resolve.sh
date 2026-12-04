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
ORIG_TLS="$(fault_state_get "$FAULT" orig-tls)"
ORIG_ENTRYPOINTS="$(fault_state_get "$FAULT" orig-entrypoints)"

# ready_of <kubectl get args> - the Ready condition's status, or nothing.
ready_of() {
  kubectl "$@" -o 'jsonpath={.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null || true
}

# A Certificate that is Ready and no longer waits on the issuer that cannot
# sign was fixed by hand; its certificate, Secret and the ingress stay as the
# learner left them.
CURRENT_ISSUER="$(kubectl -n "$NS" get certificate "$CERT" -o 'jsonpath={.spec.issuerRef.name}' 2>/dev/null || true)"
FIXED=""
if [ "$(ready_of -n "$NS" get certificate "$CERT")" = True ] &&
  { [ "$CURRENT_ISSUER" != "$BROKEN_ISSUER" ] || [ "$(ready_of get clusterissuer "$BROKEN_ISSUER")" = True ]; }; then
  FIXED=1
fi

if [ -n "$FIXED" ]; then
  echo "The certificate for $DEPLOY is renewed - leaving it and the ingress as they are."
else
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
  kubectl -n "$NS" delete certificate "$CERT" --ignore-not-found >/dev/null
  kubectl -n "$NS" delete secret "$SECRET" --ignore-not-found >/dev/null
fi

# The issuer goes unless the certificate the learner repaired still renews
# through it.
if [ -z "$FIXED" ] || [ "$CURRENT_ISSUER" != "$BROKEN_ISSUER" ]; then
  kubectl delete clusterissuer "$BROKEN_ISSUER" --ignore-not-found >/dev/null
fi

fault_state_clear "$FAULT"
echo "Resolved."
