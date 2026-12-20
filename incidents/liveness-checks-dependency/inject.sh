#!/usr/bin/env bash
set -euo pipefail

NS="${TARGET_NAMESPACE:-go-api}"
DEPLOY="${TARGET_WORKLOAD:-go-api}"
FAULT="liveness-checks-dependency"
# The window's NetworkPolicy, named as an ordinary maintenance object.
POLICY="db-maintenance-window"
# The Secret that carries the app's connection URL, named as an app's own would be.
SECRET="$DEPLOY-db"
PG_NS="${POSTGRES_NAMESPACE:-postgres}"
PG_CLUSTER="${POSTGRES_CLUSTER:-lab-postgres}"
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
LIB="$(cd "$SCRIPT_DIR/../_lib" && pwd)"
PROJECT_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"
# shellcheck source=incidents/_lib/state.sh
. "$LIB/state.sh"
# shellcheck source=incidents/_lib/render.sh
. "$LIB/render.sh"
# shellcheck source=incidents/_lib/workload.sh
. "$LIB/workload.sh"

env_value() {
  kubectl -n "$NS" get deploy "$DEPLOY" \
    -o "jsonpath={.spec.template.spec.containers[0].env[?(@.name==\"$1\")]$2}" 2>/dev/null || true
}

probe_get() {
  kubectl -n "$NS" get deploy "$DEPLOY" \
    -o "jsonpath={.spec.template.spec.containers[0].livenessProbe$1}" 2>/dev/null || true
}

# undo_and_exit <message>... - print the message, put the lab back and fail.
undo_and_exit() {
  for line in "$@"; do
    echo "$line" >&2
  done
  echo "Undoing the change..." >&2
  bash "$SCRIPT_DIR/resolve.sh" >/dev/null 2>&1 || true
  exit 1
}

# Without a record this is a first inject. With one, the originals it holds
# are kept: the Deployment now carries the fault's settings, not the lab's.
if [ -n "$(fault_state_get "$FAULT" policy)" ]; then
  if kubectl -n "$PG_NS" get networkpolicy "$POLICY" >/dev/null 2>&1; then
    echo "Fault already injected - nothing to do."
    exit 0
  fi
  ORIG_URL="$(fault_state_get "$FAULT" original-database-url)"
  ORIG_URL_SECRET="$(fault_state_get "$FAULT" original-database-secret)"
  ORIG_HEALTH="$(fault_state_get "$FAULT" original-health-check)"
  ORIG_PROBE="$(fault_state_get "$FAULT" original-probe)"
  SECRET_EXISTED="$(fault_state_get "$FAULT" secret-existed)"
else
  ORIG_URL="$(env_value DATABASE_URL .value)"
  ORIG_URL_SECRET="$(env_value DATABASE_URL .valueFrom.secretKeyRef.name)"
  ORIG_HEALTH="$(env_value HEALTH_CHECK_DATABASE .value)"
  ORIG_PROBE="$(probe_get "")"
  if kubectl -n "$NS" get secret "$SECRET" >/dev/null 2>&1; then
    SECRET_EXISTED=yes
  else
    SECRET_EXISTED=no
  fi
fi
ORIG_URL="${ORIG_URL:-none}"
ORIG_HEALTH="${ORIG_HEALTH:-none}"
ORIG_PROBE="${ORIG_PROBE:-none}"

# The database the app is moved onto. One that cannot be found stops the
# inject before anything is changed.
PRIMARY="$(kubectl -n "$PG_NS" get cluster "$PG_CLUSTER" -o 'jsonpath={.status.currentPrimary}' 2>/dev/null || true)"
if [ -z "$PRIMARY" ]; then
  echo "ERROR: no Postgres primary found for cluster $PG_CLUSTER in $PG_NS." >&2
  echo "  Bring the database up first: labctl platform up data/postgres" >&2
  exit 1
fi

SELECTOR="$(workload_selector "$NS" "$DEPLOY")"
SELECTOR="${SELECTOR:-app.kubernetes.io/name=$DEPLOY}"
POD_PORT="$(kubectl -n "$NS" get deploy "$DEPLOY" -o 'jsonpath={.spec.template.spec.containers[0].ports[0].containerPort}' 2>/dev/null || true)"
PROBE_PORT="$(probe_get .httpGet.port)"
PROBE_PORT="${PROBE_PORT:-${POD_PORT:-8080}}"
case "$PROBE_PORT" in
  '' | *[!0-9]*) PROBE_PORT="\"$PROBE_PORT\"" ;;
esac

# Arm the paging rule first so the on-call drill measures real detection.
# Tolerate a missing prometheus operator: the fault still works unpaged.
MON_NS="${MONITORING_NAMESPACE:-monitoring}"
render_rule "$SCRIPT_DIR/alerts/rule.yaml" | kubectl apply -n "$MON_NS" -f - >/dev/null 2>&1 ||
  echo "Note: the alert rule could not be installed (a lab without monitoring has none), so this incident does not page. The brief is your alert."

fault_state_save "$FAULT" "policy=$POLICY" "secret=$SECRET" "secret-existed=$SECRET_EXISTED" \
  "original-database-url=$ORIG_URL" "original-database-secret=$ORIG_URL_SECRET" \
  "original-health-check=$ORIG_HEALTH" "original-probe=$ORIG_PROBE"

# Pods running before the change: their probe events are not this fault's.
BEFORE=" $(kubectl -n "$NS" get pods -l "$SELECTOR" -o 'jsonpath={.items[*].metadata.name}' 2>/dev/null || true) "

# Nothing printed here names the fault: the brief is fault.yaml's description
# and the page this armed.
echo "Rolling out a config update to $NS/$DEPLOY..."

# The app on the lab's Postgres, with its liveness probe on /health and
# /health set to ping the database. The database is still reachable, so the
# pods of this rollout come up healthy.
if [ -z "$ORIG_URL_SECRET" ] && [ "$ORIG_URL" = none ]; then
  if [ "$SECRET_EXISTED" = no ]; then
    DB_USER="$(kubectl -n "$PG_NS" get secret "$PG_CLUSTER-app" -o 'go-template={{.data.username | base64decode}}')"
    DB_PASS="$(kubectl -n "$PG_NS" get secret "$PG_CLUSTER-app" -o 'go-template={{.data.password | base64decode}}')"
    DB_NAME="$(kubectl -n "$PG_NS" get secret "$PG_CLUSTER-app" -o 'go-template={{.data.dbname | base64decode}}')"
    # CloudNativePG generates passwords from letters and digits, which need no
    # escaping in a URL.
    kubectl -n "$NS" create secret generic "$SECRET" \
      "--from-literal=DATABASE_URL=postgres://$DB_USER:$DB_PASS@$PG_CLUSTER-rw.$PG_NS.svc.cluster.local:5432/$DB_NAME" \
      --dry-run=client -o yaml | kubectl -n "$NS" apply -f - >/dev/null
  fi
  kubectl -n "$NS" set env "deploy/$DEPLOY" "--from=secret/$SECRET" --keys=DATABASE_URL >/dev/null
fi
kubectl -n "$NS" set env "deploy/$DEPLOY" HEALTH_CHECK_DATABASE=true >/dev/null
kubectl -n "$NS" patch deploy "$DEPLOY" --type=json -p \
  "[{\"op\":\"add\",\"path\":\"/spec/template/spec/containers/0/livenessProbe\",\"value\":{\"httpGet\":{\"path\":\"/health\",\"port\":$PROBE_PORT,\"scheme\":\"HTTP\"},\"initialDelaySeconds\":10,\"periodSeconds\":10,\"timeoutSeconds\":3,\"failureThreshold\":3}}]" >/dev/null
if ! kubectl -n "$NS" rollout status "deploy/$DEPLOY" --timeout=180s >/dev/null 2>&1; then
  undo_and_exit "ERROR: $NS/$DEPLOY did not finish rolling out within 180s." \
    "  Check its pods: kubectl -n $NS get pods."
fi

# An image older than the health check setting ignores it, and the fault would
# never take effect. Its /version lists the features it has.
POD="$(running_pod "$NS" "$SELECTOR")"
if [ -n "$POD" ]; then
  VERSION="$(pod_get "$NS" "$POD" "${POD_PORT:-8080}" /version || true)"
  case "$VERSION" in
    *'"database"'*'"health-database"'* | *'"health-database"'*'"database"'*) ;;
    *)
      undo_and_exit "ERROR: $NS/$DEPLOY does not support a database health check: its image predates it." \
        "  Rebuild it, then inject again: labctl app build $DEPLOY && labctl app deploy $DEPLOY"
      ;;
  esac
fi

# The maintenance window: the database's pods admit every namespace but the
# app's. An allow list on the database side also holds for app pods that start
# later, since a new pod's address is never on it. Status and metrics stay open.
cat <<YAML | kubectl apply -n "$PG_NS" -f - >/dev/null
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: $POLICY
  namespace: $PG_NS
spec:
  podSelector:
    matchLabels:
      cnpg.io/cluster: "$PG_CLUSTER"
  policyTypes:
    - Ingress
  ingress:
    - from:
        - namespaceSelector:
            matchExpressions:
              - key: kubernetes.io/metadata.name
                operator: NotIn
                values:
                  - $NS
    - ports:
        - port: 8000
        - port: 9187
YAML

# A policy governs new connections only, and the app keeps the ones it has
# open, so the pods turn over to find the database gone.
kubectl -n "$NS" rollout restart "deploy/$DEPLOY" >/dev/null
kubectl -n "$NS" rollout status "deploy/$DEPLOY" --timeout=120s >/dev/null 2>&1 || true

# A policy stops new connections only, so the database closes the sessions the
# app's pods already hold.
cut_app_sessions() {
  ips="$(kubectl -n "$NS" get pods -l "$SELECTOR" -o 'jsonpath={range .items[*]}{.status.podIP}{" "}{end}' 2>/dev/null || true)"
  list=""
  for ip in $ips; do
    list="${list:+$list,}'$ip'"
  done
  [ -n "$list" ] || return 0
  kubectl -n "$PG_NS" exec "$PRIMARY" -c postgres -- psql -U postgres -Atc \
    "select count(pg_terminate_backend(pid)) from pg_stat_activity where host(client_addr) in ($list)" \
    >/dev/null 2>&1 || true
}
cut_app_sessions

# Requests make the outage visible on the dashboards and fire the page.
SVC_PORT="$(kubectl -n "$NS" get svc "$DEPLOY" -o 'jsonpath={.spec.ports[0].port}' 2>/dev/null || true)"
TRAFFIC_PROFILE=steady \
  TRAFFIC_TARGET="http://$DEPLOY.$NS.svc.cluster.local:${SVC_PORT:-8080}/" \
  TRAFFIC_RPS="${FAULT_RPS:-10}" \
  TRAFFIC_DURATION="${FAULT_DURATION:-30m}" \
  bash "$PROJECT_ROOT/src/services/traffic/start.sh" >/dev/null 2>&1 ||
  echo "Note: traffic generator not started - run 'labctl traffic start --app $DEPLOY' to see the errors."

# Return once the kubelet has failed the probe on a pod from this change, so
# the first status check sees the fault. FAULT_WAIT_SECONDS=0 skips the wait.
probe_failed_on_new_pod() {
  kubectl -n "$NS" get events --field-selector=reason=Unhealthy \
    -o 'jsonpath={range .items[*]}{.involvedObject.name}|{.message}{"\n"}{end}' 2>/dev/null |
    grep '|Liveness probe failed' | cut -d'|' -f1 | while read -r pod; do
    case "$BEFORE" in
      *" $pod "*) ;;
      *) case "$pod" in "$DEPLOY"-*) echo "$pod" ;; esac ;;
    esac
  done
}
WAIT_SECONDS="${FAULT_WAIT_SECONDS:-120}"
waited=0
while [ "$waited" -lt "$WAIT_SECONDS" ] && [ -z "$(probe_failed_on_new_pod)" ]; do
  sleep 5
  waited=$((waited + 5))
  if [ $((waited % 15)) -eq 0 ]; then
    cut_app_sessions
  fi
done
echo "Done."
