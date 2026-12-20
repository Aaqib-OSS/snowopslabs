#!/usr/bin/env bash
set -euo pipefail

NS="${TARGET_NAMESPACE:-go-api}"
DEPLOY="${TARGET_WORKLOAD:-go-api}"
FAULT="tls-cert-renewal-failed"
# The certificate and its Secret take the names the security-compliance
# scenario uses; the issuer is the one a team migrating CAs would have made.
CERT="$DEPLOY-tls"
SECRET="$DEPLOY-tls-secret"
GOOD_ISSUER="lab-ca-issuer"
BROKEN_ISSUER="internal-ca-issuer"
BROKEN_CA_SECRET="internal-ca-secret"
CM_NS="cert-manager"
ENTRYPOINTS='traefik.ingress.kubernetes.io/router.entrypoints'
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
LIB="$(cd "$SCRIPT_DIR/../_lib" && pwd)"
# shellcheck source=incidents/_lib/state.sh
. "$LIB/state.sh"
# shellcheck source=incidents/_lib/render.sh
. "$LIB/render.sh"

if [ -n "$(fault_state_get "$FAULT" certificate)" ]; then
  echo "Fault already injected - nothing to do."
  exit 0
fi

if ! command -v openssl >/dev/null 2>&1; then
  echo "ERROR: openssl is needed to issue the expired certificate, and it is not on PATH." >&2
  exit 1
fi

HOST="$(kubectl -n "$NS" get ingress "$DEPLOY" -o 'jsonpath={.spec.rules[0].host}' 2>/dev/null || true)"
if [ -z "$HOST" ]; then
  echo "ERROR: ingress $NS/$DEPLOY has no host to serve a certificate for." >&2
  echo "  Deploy the app with its ingress: labctl app deploy $DEPLOY" >&2
  exit 1
fi

# The expired certificate is signed by the lab CA the working issuer uses, so
# it reads as a real certificate that ran out.
CA_SECRET="$(kubectl get clusterissuer "$GOOD_ISSUER" -o 'jsonpath={.spec.ca.secretName}' 2>/dev/null || true)"
if [ -z "$CA_SECRET" ]; then
  echo "ERROR: ClusterIssuer $GOOD_ISSUER not found, so there is no lab CA to issue from." >&2
  echo "  Install cert-manager: labctl platform up security/tls" >&2
  exit 1
fi

# Objects with these names are somebody else's unless this fault recorded them.
for existing in "clusterissuer $BROKEN_ISSUER" "-n $CM_NS secret $BROKEN_CA_SECRET" \
  "-n $NS certificate $CERT" "-n $NS secret $SECRET"; do
  # shellcheck disable=SC2086  # the words are kubectl arguments
  if [ -n "$(kubectl get $existing -o name 2>/dev/null || true)" ]; then
    echo "ERROR: $existing already exists and would be overwritten." >&2
    echo "  Inject into a lab without it, or remove it first: kubectl delete $existing" >&2
    exit 1
  fi
done

TMP="$(mktemp -d "${TMPDIR:-/tmp}/tls-cert.XXXXXX")"
trap 'rm -rf "$TMP"' EXIT
for key in crt key; do
  kubectl -n "$CM_NS" get secret "$CA_SECRET" -o "jsonpath={.data.tls\\.$key}" 2>/dev/null |
    base64 -d >"$TMP/ca.$key" 2>/dev/null || true
  if [ ! -s "$TMP/ca.$key" ]; then
    echo "ERROR: could not read tls.$key from the lab CA Secret $CM_NS/$CA_SECRET." >&2
    echo "  Check that cert-manager issued it: kubectl -n $CM_NS get certificate lab-ca" >&2
    exit 1
  fi
done

# utc_stamp <days ago> - the time that many days ago as YYMMDDHHMMSSZ, the
# form `openssl ca -startdate/-enddate` reads. POSIX date cannot do arithmetic,
# so awk converts the date to a day count and back.
utc_stamp() {
  date -u '+%Y %m %d %H %M %S' | awk -v back="$1" '{
    y = $1 + 0; m = $2 + 0; d = $3 + 0
    y -= (m <= 2); era = int(y / 400); yoe = y - era * 400
    doy = int((153 * ((m + 9) % 12) + 2) / 5) + d - 1
    n = era * 146097 + yoe * 365 + int(yoe / 4) - int(yoe / 100) + doy - back
    era = int(n / 146097); doe = n - era * 146097
    yoe = int((doe - int(doe / 1460) + int(doe / 36524) - int(doe / 146096)) / 365)
    doy = doe - (365 * yoe + int(yoe / 4) - int(yoe / 100))
    mp = int((5 * doy + 2) / 153)
    d = doy - int((153 * mp + 2) / 5) + 1
    m = mp < 10 ? mp + 3 : mp - 9
    y = yoe + era * 400 + (m <= 2)
    printf "%02d%02d%02d%s%s%sZ\n", y % 100, m, d, $4, $5, $6
  }'
}

# A 90 day certificate for the host that ran out yesterday, as cert-manager
# would have left it when its last renewal never happened.
: >"$TMP/index.txt"
echo 01 >"$TMP/serial"
cat >"$TMP/openssl.cnf" <<EOF
[ req ]
distinguished_name = dn
prompt = no
[ dn ]
CN = $HOST
[ ca ]
default_ca = lab
[ lab ]
database = $TMP/index.txt
new_certs_dir = $TMP
serial = $TMP/serial
default_md = sha256
policy = any
unique_subject = no
[ any ]
commonName = supplied
[ server ]
basicConstraints = CA:FALSE
keyUsage = critical, digitalSignature, keyEncipherment
extendedKeyUsage = serverAuth
subjectAltName = DNS:$HOST
EOF
if ! {
  openssl req -new -config "$TMP/openssl.cnf" -newkey rsa:2048 -nodes \
    -keyout "$TMP/tls.key" -out "$TMP/tls.csr" &&
    openssl ca -batch -notext -config "$TMP/openssl.cnf" -name lab -extensions server \
      -cert "$TMP/ca.crt" -keyfile "$TMP/ca.key" -in "$TMP/tls.csr" -out "$TMP/tls.crt" \
      -startdate "$(utc_stamp 91)" -enddate "$(utc_stamp 1)"
} >"$TMP/openssl.log" 2>&1; then
  echo "ERROR: openssl could not issue the certificate:" >&2
  sed 's/^/  /' "$TMP/openssl.log" >&2
  exit 1
fi

# The ingress is changed to serve the Secret, so what it held before is what
# resolve puts back.
ORIG_TLS="$(kubectl -n "$NS" get ingress "$DEPLOY" -o 'jsonpath={.spec.tls}' 2>/dev/null || true)"
ORIG_ENTRYPOINTS="$(kubectl -n "$NS" get ingress "$DEPLOY" \
  -o 'jsonpath={.metadata.annotations.traefik\.ingress\.kubernetes\.io/router\.entrypoints}' 2>/dev/null || true)"
fault_state_save "$FAULT" "certificate=$CERT" "secret=$SECRET" "issuer=$BROKEN_ISSUER" "ca-secret=$BROKEN_CA_SECRET" \
  "host=$HOST" "orig-tls=$ORIG_TLS" "orig-entrypoints=$ORIG_ENTRYPOINTS"

# Arm the paging rule first so the on-call drill measures real detection.
# Tolerate a missing prometheus operator: the fault still works unpaged.
MON_NS="${MONITORING_NAMESPACE:-monitoring}"
render_rule "$SCRIPT_DIR/alerts/rule.yaml" | kubectl apply -n "$MON_NS" -f - >/dev/null 2>&1 ||
  echo "Note: the alert rule could not be installed (a lab without monitoring has none), so this incident does not page. The brief is your alert."

echo "Renewing the certificate for $HOST..."
kubectl apply -f - <"$SCRIPT_DIR/manifests/broken-issuer.yaml" >/dev/null
# The Secret carries the annotations cert-manager writes on a certificate it
# issued, naming the working issuer that signed it before the Certificate moved.
kubectl -n "$NS" create secret tls "$SECRET" --cert="$TMP/tls.crt" --key="$TMP/tls.key" \
  --dry-run=client -o yaml | awk -v cert="$CERT" -v host="$HOST" -v issuer="$GOOD_ISSUER" '
  { print }
  /^metadata:/ {
    print "  annotations:"
    print "    cert-manager.io/certificate-name: " cert
    print "    cert-manager.io/common-name: " host
    print "    cert-manager.io/alt-names: " host
    print "    cert-manager.io/issuer-name: " issuer
    print "    cert-manager.io/issuer-kind: ClusterIssuer"
    print "    cert-manager.io/issuer-group: cert-manager.io"
  }' | kubectl create -f - >/dev/null
render_targeted "$SCRIPT_DIR/manifests/certificate.yaml" | sed \
  -e "s|\${CERT_NAME}|$CERT|g" -e "s|\${CERT_SECRET}|$SECRET|g" \
  -e "s|\${CERT_HOST}|$HOST|g" -e "s|\${CERT_ISSUER}|$BROKEN_ISSUER|g" |
  kubectl apply -f - >/dev/null
kubectl -n "$NS" patch ingress "$DEPLOY" --type=merge -p \
  "{\"metadata\":{\"annotations\":{\"$ENTRYPOINTS\":\"web,websecure\"}},\"spec\":{\"tls\":[{\"hosts\":[\"$HOST\"],\"secretName\":\"$SECRET\"}]}}" >/dev/null

# Return once the issuer reports the missing Secret, so the first look at the
# Certificate already has something to read. FAULT_WAIT_SECONDS=0 skips this.
waited=0
while [ "$waited" -lt "${FAULT_WAIT_SECONDS:-60}" ]; do
  [ "$(kubectl get clusterissuer "$BROKEN_ISSUER" \
    -o 'jsonpath={.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null || true)" != False ] || break
  sleep 3
  waited=$((waited + 3))
done
echo "Done."
