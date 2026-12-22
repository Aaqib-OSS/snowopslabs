#!/usr/bin/env bash
set -euo pipefail

NS="${TARGET_NAMESPACE:-go-api}"
DEPLOY="${TARGET_WORKLOAD:-go-api}"
FAULT="webhook-cert-expired"
# The webhook and its backend take the names a platform team would give them;
# the record below is what marks them as this fault's.
WEBHOOK="pod-policy"
WEBHOOK_NS="pod-policy"
SERVICE="pod-policy-webhook"
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
LIB="$(cd "$SCRIPT_DIR/../_lib" && pwd)"
# shellcheck source=incidents/_lib/state.sh
. "$LIB/state.sh"
# shellcheck source=incidents/_lib/render.sh
. "$LIB/render.sh"
# shellcheck source=incidents/_lib/workload.sh
. "$LIB/workload.sh"
# shellcheck source=incidents/_lib/participants.sh
. "$LIB/participants.sh"

# A webhook of this name is the fault when the record says so, and somebody
# else's when it does not.
if [ -n "$(kubectl get validatingwebhookconfiguration "$WEBHOOK" \
  -o 'jsonpath={.webhooks[0].clientConfig.service.name}' 2>/dev/null || true)" ]; then
  if [ -n "$(fault_state_get "$FAULT" webhook)" ]; then
    echo "Fault already injected - nothing to do."
    exit 0
  fi
  echo "ERROR: a ValidatingWebhookConfiguration named $WEBHOOK already exists and would be overwritten." >&2
  echo "  Inject into a lab without it, or remove it first: kubectl get validatingwebhookconfiguration $WEBHOOK -o yaml" >&2
  exit 1
fi
# resolve.sh deletes the namespace without waiting, so an inject that follows
# it closely finds it Terminating. Applying into it succeeds and the namespace
# then takes the backend with it: the webhook would call a Service that is gone.
if [ "$(kubectl get namespace "$WEBHOOK_NS" -o 'jsonpath={.status.phase}' 2>/dev/null || true)" = Terminating ]; then
  echo "Waiting for the previous run to finish cleaning up..."
  for _ in $(seq 1 60); do
    kubectl get namespace "$WEBHOOK_NS" >/dev/null 2>&1 || break
    sleep 2
  done
  if kubectl get namespace "$WEBHOOK_NS" >/dev/null 2>&1; then
    echo "ERROR: namespace $WEBHOOK_NS is still being deleted after 120s; try again in a minute." >&2
    exit 1
  fi
fi
if [ "$(kubectl get namespace "$WEBHOOK_NS" -o 'jsonpath={.status.phase}' 2>/dev/null || true)" = Active ] &&
  [ -z "$(fault_state_get "$FAULT" namespace)" ]; then
  echo "ERROR: a namespace named $WEBHOOK_NS already exists and is not this lab's." >&2
  echo "  Inject into a lab without it, or remove it first: kubectl delete namespace $WEBHOOK_NS" >&2
  exit 1
fi

if ! command -v openssl >/dev/null 2>&1; then
  echo "ERROR: openssl is needed to issue the webhook's certificate, and it is not on PATH." >&2
  exit 1
fi

# The rule asks for a label the workload's pods already carry, one of its
# selector's keys, so the only thing that stops them is the certificate.
SELECTOR="$(workload_selector "$NS" "$DEPLOY")"
case ",$SELECTOR," in
  *,app.kubernetes.io/name=*) LABEL=app.kubernetes.io/name ;;
  *) LABEL="$(printf '%s' "$SELECTOR" | cut -d, -f1 | cut -d= -f1)" ;;
esac
LABEL="${LABEL:-app.kubernetes.io/name}"
WAIT_SECONDS="${FAULT_WAIT_SECONDS:-60}"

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

# A CA that is still valid, and a serving certificate it signed for 90 days
# that ran out yesterday. Nothing renews it.
TMP="$(mktemp -d "${TMPDIR:-/tmp}/pod-policy.XXXXXX")"
trap 'rm -rf "$TMP"' EXIT
HOST="$SERVICE.$WEBHOOK_NS.svc"
: >"$TMP/index.txt"
echo 01 >"$TMP/serial"
cat >"$TMP/openssl.cnf" <<EOF
[ req ]
distinguished_name = dn
prompt = no
[ dn ]
CN = pod-policy-ca
[ ca_ext ]
basicConstraints = critical, CA:TRUE
keyUsage = critical, keyCertSign, cRLSign
subjectKeyIdentifier = hash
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
subjectAltName = DNS:$HOST, DNS:$HOST.cluster.local
EOF
if ! {
  openssl req -x509 -config "$TMP/openssl.cnf" -extensions ca_ext -newkey rsa:2048 -nodes \
    -days 3650 -keyout "$TMP/ca.key" -out "$TMP/ca.crt" &&
    openssl req -new -config "$TMP/openssl.cnf" -newkey rsa:2048 -nodes -subj "/CN=$HOST" \
      -keyout "$TMP/tls.key" -out "$TMP/tls.csr" &&
    openssl ca -batch -notext -config "$TMP/openssl.cnf" -name lab -extensions server \
      -cert "$TMP/ca.crt" -keyfile "$TMP/ca.key" -in "$TMP/tls.csr" -out "$TMP/tls.crt" \
      -startdate "$(utc_stamp 91)" -enddate "$(utc_stamp 1)"
} >"$TMP/openssl.log" 2>&1; then
  echo "ERROR: openssl could not issue the webhook's certificate:" >&2
  sed 's/^/  /' "$TMP/openssl.log" >&2
  exit 1
fi
CA_BUNDLE="$(base64 <"$TMP/ca.crt" | tr -d '\n')"

# Arm the paging rule first so the on-call drill measures real detection.
# Tolerate a missing prometheus operator: the fault still works unpaged.
MON_NS="${MONITORING_NAMESPACE:-monitoring}"
render_rule "$SCRIPT_DIR/alerts/rule.yaml" | kubectl apply -n "$MON_NS" -f - >/dev/null 2>&1 ||
  echo "Note: the alert rule could not be installed (a lab without monitoring has none), so this incident does not page. The brief is your alert."

fault_state_save "$FAULT" "webhook=$WEBHOOK" "namespace=$WEBHOOK_NS" "label=$LABEL"

# Nothing printed here names the fault: the brief is fault.yaml's description
# and the page this armed.
render() {
  render_targeted "$1" | sed -e "s|\${WEBHOOK_NAMESPACE}|$WEBHOOK_NS|g" \
    -e "s|\${REQUIRED_LABEL}|$LABEL|g" -e "s|\${CA_BUNDLE}|$CA_BUNDLE|g"
}
echo "Rolling out the pod labelling policy to $NS..."
render "$SCRIPT_DIR/manifests/webhook.yaml" | kubectl apply -f - >/dev/null
grant_participants "$WEBHOOK_NS"
kubectl -n "$WEBHOOK_NS" create secret tls "$SERVICE-tls" --cert="$TMP/tls.crt" --key="$TMP/tls.key" \
  --dry-run=client -o yaml | kubectl apply -f - >/dev/null
kubectl -n "$WEBHOOK_NS" rollout status "deploy/$SERVICE" --timeout=180s >/dev/null 2>&1 ||
  echo "Note: the policy service is not ready yet; new pods in $NS are refused either way."
render "$SCRIPT_DIR/manifests/webhook-config.yaml" | kubectl apply -f - >/dev/null

# A Service that has just been created refuses connections for a moment. Wait
# until the API server reaches it and rejects its certificate, so the release's
# events name the real cause. Nothing is created: it is a server-side dry run.
waited=0
while [ "$waited" -lt "$WAIT_SECONDS" ]; do
  case "$(kubectl -n "$NS" run "$DEPLOY-admission" --image=registry.k8s.io/pause:3.10 \
    --restart=Never --dry-run=server -o name 2>&1 || true)" in
    *x509*) break ;;
  esac
  sleep 2
  waited=$((waited + 2))
done

# Running pods are never asked again, so the app keeps serving until something
# creates a pod. A release does.
echo "Rolling out $DEPLOY..."
kubectl -n "$NS" rollout restart "deploy/$DEPLOY" >/dev/null

# Return once the new ReplicaSet reports that it cannot create pods, so the
# first status check sees it. FAULT_WAIT_SECONDS=0 skips both waits.
waited=0
while [ "$waited" -lt "$WAIT_SECONDS" ]; do
  [ "$(kubectl -n "$NS" get deploy "$DEPLOY" \
    -o 'jsonpath={.status.conditions[?(@.type=="ReplicaFailure")].status}' 2>/dev/null || true)" != True ] || break
  sleep 3
  waited=$((waited + 3))
done
echo "Done."
