#!/usr/bin/env bash
# Passes (exit 0) when the fault is resolved: the ingress serves the workload's
# host over TLS from a Secret whose certificate is unexpired and signed by the
# lab CA, and a Certificate that manages that Secret is Ready through an issuer
# that is Ready.
#
# It grades the outcome, so repointing the issuer, restoring the issuer's CA
# Secret, and forcing a reissue all pass. A certificate pasted into the Secret
# by hand, or the ingress dropping TLS, does not: the first has no working
# renewal behind it or is not signed by the lab CA, the second serves no
# certificate at all.
set -euo pipefail
NS="${TARGET_NAMESPACE:-go-api}"
DEPLOY="${TARGET_WORKLOAD:-go-api}"
GOOD_ISSUER="lab-ca-issuer"
CM_NS="cert-manager"

if ! command -v openssl >/dev/null 2>&1; then
  echo "FAIL: openssl is needed to read the served certificate, and it is not on PATH." >&2
  exit 1
fi

HOST="$(kubectl -n "$NS" get ingress "$DEPLOY" -o 'jsonpath={.spec.rules[0].host}' 2>/dev/null || true)"
if [ -z "$HOST" ]; then
  echo "FAIL: could not read ingress $NS/$DEPLOY. Is the cluster reachable and the app deployed?" >&2
  exit 1
fi

# "<secretName>|<hosts>" for each entry in the ingress's spec.tls.
TLS="$(kubectl -n "$NS" get ingress "$DEPLOY" \
  -o 'jsonpath={range .spec.tls[*]}{.secretName}{"|"}{.hosts[*]}{"\n"}{end}' 2>/dev/null || true)"
if [ -z "$TLS" ]; then
  echo "FAIL: ingress $NS/$DEPLOY has no tls section, so $HOST is served over plain HTTP and no certificate protects it." >&2
  echo "  Removing TLS hides the certificate error; it does not fix it. Serve the host over TLS again." >&2
  exit 1
fi
SECRET="$(printf '%s\n' "$TLS" | awk -F'|' -v host="$HOST" '{
  n = split($2, hosts, " ")
  for (i = 1; i <= n; i++) if (hosts[i] == host) { print $1; exit }
}')"
if [ -z "$SECRET" ]; then
  echo "FAIL: no tls entry of ingress $NS/$DEPLOY covers $HOST." >&2
  printf '%s\n' "$TLS" | sed 's/^/  /' >&2
  exit 1
fi

TMP="$(mktemp -d "${TMPDIR:-/tmp}/tls-check.XXXXXX")"
trap 'rm -rf "$TMP"' EXIT

# secret_cert <namespace> <secret> <file> - write the PEM in the Secret's tls.crt.
secret_cert() {
  kubectl -n "$1" get secret "$2" -o 'jsonpath={.data.tls\.crt}' 2>/dev/null | base64 -d >"$3" 2>/dev/null || true
  [ -s "$3" ]
}

if ! secret_cert "$NS" "$SECRET" "$TMP/served.crt"; then
  echo "FAIL: Secret $NS/$SECRET has no certificate, so the ingress has nothing to serve for $HOST." >&2
  exit 1
fi
if ! openssl x509 -in "$TMP/served.crt" -noout -checkend 0 >/dev/null 2>&1; then
  echo "FAIL: the certificate served for $HOST is expired or unreadable:" >&2
  openssl x509 -in "$TMP/served.crt" -noout -enddate 2>&1 | sed 's/^/  /' >&2 || true
  echo "  Stuck? '${LAB_HINT_COMMAND:-labctl incident hint}' walks you in.${LAB_HINT_COST:+ Each hint costs ${LAB_HINT_COST}% of the score.}" >&2
  exit 1
fi

CA_SECRET="$(kubectl get clusterissuer "$GOOD_ISSUER" -o 'jsonpath={.spec.ca.secretName}' 2>/dev/null || true)"
if [ -z "$CA_SECRET" ] || ! secret_cert "$CM_NS" "$CA_SECRET" "$TMP/ca.crt"; then
  echo "FAIL: could not read the lab CA ($GOOD_ISSUER) to check who signed the certificate for $HOST." >&2
  exit 1
fi
if ! openssl verify -CAfile "$TMP/ca.crt" "$TMP/served.crt" >/dev/null 2>&1; then
  echo "FAIL: the certificate served for $HOST was not signed by the lab CA:" >&2
  openssl x509 -in "$TMP/served.crt" -noout -issuer -enddate 2>&1 | sed 's/^/  /' >&2 || true
  echo "  Clients trust the lab CA, not this one, whether the certificate was made by hand or by an issuer with a new CA." >&2
  echo "  Let $GOOD_ISSUER sign it, or give the issuer the lab CA's key pair." >&2
  exit 1
fi

# "<name>|<secretName>|<Ready>|<issuer kind>|<issuer name>" per Certificate.
CERTS="$(kubectl -n "$NS" get certificate \
  -o 'jsonpath={range .items[*]}{.metadata.name}{"|"}{.spec.secretName}{"|"}{.status.conditions[?(@.type=="Ready")].status}{"|"}{.spec.issuerRef.kind}{"|"}{.spec.issuerRef.name}{"\n"}{end}' 2>/dev/null || true)"
MANAGED="$(printf '%s\n' "$CERTS" | awk -F'|' -v secret="$SECRET" '$2 == secret')"
if [ -z "$MANAGED" ]; then
  echo "FAIL: no Certificate in $NS manages Secret $SECRET, so nothing will renew its certificate." >&2
  echo "  Create one with issuerRef $GOOD_ISSUER and secretName $SECRET." >&2
  exit 1
fi
READY="$(printf '%s\n' "$MANAGED" | awk -F'|' '$3 == "True" { print; exit }')"
if [ -z "$READY" ]; then
  NAME="$(printf '%s\n' "$MANAGED" | head -1 | cut -d'|' -f1)"
  echo "FAIL: Certificate $NS/$NAME is not Ready:" >&2
  kubectl -n "$NS" get certificate "$NAME" \
    -o 'jsonpath={.status.conditions[?(@.type=="Ready")].message}' 2>/dev/null | sed 's/^/  /' >&2 || true
  echo >&2
  echo "  Follow it: kubectl -n $NS describe certificate $NAME" >&2
  exit 1
fi

# A Ready Certificate whose issuer cannot sign would be Ready only until the
# next renewal, so the issuer has to be Ready as well.
KIND="$(printf '%s\n' "$READY" | cut -d'|' -f4)"
ISSUER="$(printf '%s\n' "$READY" | cut -d'|' -f5)"
case "$KIND" in
  Issuer) ISSUER_STATUS="$(kubectl -n "$NS" get issuer "$ISSUER" -o 'jsonpath={.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null || true)" ;;
  *) ISSUER_STATUS="$(kubectl get clusterissuer "$ISSUER" -o 'jsonpath={.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null || true)" ;;
esac
if [ "$ISSUER_STATUS" != True ]; then
  echo "FAIL: the Certificate renews through ${KIND:-ClusterIssuer} $ISSUER, which is not Ready." >&2
  echo "  The certificate in the Secret is valid now, but the next renewal would fail. Point the Certificate at $GOOD_ISSUER." >&2
  exit 1
fi

echo "OK: $HOST is served with a lab CA certificate that is valid until $(openssl x509 -in "$TMP/served.crt" -noout -enddate | cut -d= -f2), and its Certificate renews through $ISSUER."
