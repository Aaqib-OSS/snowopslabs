#!/usr/bin/env bash
set -euo pipefail

NS="${TARGET_NAMESPACE:-go-api}"
DEPLOY="${TARGET_WORKLOAD:-go-api}"
FAULT="postgres-too-many-clients"
# The Secret that carries the app's connection URL, named as an app's own would be.
SECRET="$DEPLOY-db"
PG_NS="${POSTGRES_NAMESPACE:-postgres}"
PG_CLUSTER="${POSTGRES_CLUSTER:-lab-postgres}"
BASELINE_POOL=5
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

# psql_primary <sql> - run a statement on the primary and print its rows.
psql_primary() {
  kubectl -n "$PG_NS" exec "$PRIMARY" -c postgres -- psql -U postgres -tAc "$1" | tr -d ' \r'
}

# serving_pods - the names of the Running pods that are not being deleted.
serving_pods() {
  kubectl -n "$NS" get pods -l "$SELECTOR" --field-selector=status.phase=Running \
    -o 'jsonpath={range .items[*]}{.metadata.name} {.metadata.deletionTimestamp}{"\n"}{end}' 2>/dev/null |
    awk 'NF == 1 { print $1 }' || true
}

# Without a record this is a first inject. With one, the originals it holds
# are kept: the Deployment now carries the fault's settings, not the lab's.
if [ -n "$(fault_state_get "$FAULT" pool)" ]; then
  FAULT_POOL_RECORDED="$(fault_state_get "$FAULT" pool)"
  if [ "$(env_value DB_POOL_SIZE .value)" = "$FAULT_POOL_RECORDED" ]; then
    echo "Fault already injected - nothing to do."
    exit 0
  fi
  ORIG_URL="$(fault_state_get "$FAULT" original-database-url)"
  ORIG_URL_SECRET="$(fault_state_get "$FAULT" original-database-secret)"
  ORIG_POOL="$(fault_state_get "$FAULT" original-pool)"
  ORIG_REPLICAS="$(fault_state_get "$FAULT" original-replicas)"
  SECRET_EXISTED="$(fault_state_get "$FAULT" secret-existed)"
else
  ORIG_URL="$(env_value DATABASE_URL .value)"
  ORIG_URL_SECRET="$(env_value DATABASE_URL .valueFrom.secretKeyRef.name)"
  ORIG_POOL="$(env_value DB_POOL_SIZE .value)"
  ORIG_REPLICAS="$(kubectl -n "$NS" get deploy "$DEPLOY" -o 'jsonpath={.spec.replicas}' 2>/dev/null || true)"
  if kubectl -n "$NS" get secret "$SECRET" >/dev/null 2>&1; then
    SECRET_EXISTED=yes
  else
    SECRET_EXISTED=no
  fi
fi
ORIG_URL="${ORIG_URL:-none}"
ORIG_POOL="${ORIG_POOL:-none}"
ORIG_REPLICAS="${ORIG_REPLICAS:-1}"

# What is read before anything is changed: where the database is and how many
# connections it accepts. A database that cannot answer stops the inject here.
PRIMARY="$(kubectl -n "$PG_NS" get cluster "$PG_CLUSTER" -o 'jsonpath={.status.currentPrimary}' 2>/dev/null || true)"
if [ -z "$PRIMARY" ]; then
  echo "ERROR: no Postgres primary found for cluster $PG_CLUSTER in $PG_NS." >&2
  echo "  Bring the database up first: labctl platform up data/postgres" >&2
  exit 1
fi
MAX="$(psql_primary 'show max_connections' 2>/dev/null || true)"
case "$MAX" in
  '' | *[!0-9]*)
    echo "ERROR: could not read max_connections from $PRIMARY in $PG_NS." >&2
    echo "  Check that the database is Ready: kubectl -n $PG_NS get cluster $PG_CLUSTER" >&2
    exit 1
    ;;
esac

# Two replicas at least, so a second pod can be left without a connection. The
# pool is sized so that all the pods but one together hold every connection the
# server will give a client: 1.3 times max_connections, split over them.
REPLICAS="$ORIG_REPLICAS"
[ "$REPLICAS" -ge 2 ] || REPLICAS=2
STEP=$((10 * (REPLICAS - 1)))
POOL=$(((13 * MAX + STEP - 1) / STEP))

SELECTOR="$(workload_selector "$NS" "$DEPLOY")"
POD_PORT="$(kubectl -n "$NS" get deploy "$DEPLOY" -o 'jsonpath={.spec.template.spec.containers[0].ports[0].containerPort}' 2>/dev/null || true)"

# Arm the paging rule first so the on-call drill measures real detection.
# Tolerate a missing prometheus operator: the fault still works unpaged.
MON_NS="${MONITORING_NAMESPACE:-monitoring}"
render_rule "$SCRIPT_DIR/alerts/rule.yaml" | kubectl apply -n "$MON_NS" -f - >/dev/null 2>&1 ||
  echo "Note: alert rule not installed (monitoring stack missing?) - continuing without paging."

fault_state_save "$FAULT" "secret=$SECRET" "secret-existed=$SECRET_EXISTED" \
  "original-database-url=$ORIG_URL" "original-database-secret=$ORIG_URL_SECRET" \
  "original-pool=$ORIG_POOL" "original-replicas=$ORIG_REPLICAS" "pool=$POOL"

# Nothing printed here names the fault: the brief is fault.yaml's description
# and the page this armed.
echo "Rolling out the database move to $NS..."

# The baseline: the app on the lab's Postgres with a small pool, as it ran
# before the change.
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
kubectl -n "$NS" set env "deploy/$DEPLOY" "DB_POOL_SIZE=$BASELINE_POOL" >/dev/null
# The image probe below must reach a pod of the new spec, so the rollout has
# to finish first.
if ! kubectl -n "$NS" rollout status "deploy/$DEPLOY" --timeout=180s >/dev/null 2>&1; then
  echo "ERROR: $NS/$DEPLOY did not finish rolling out onto the database within 180s." >&2
  echo "  Check its pods: kubectl -n $NS get pods. Undoing the change..." >&2
  bash "$SCRIPT_DIR/resolve.sh" >/dev/null 2>&1 || true
  exit 1
fi

# An image older than the database setting ignores it, and the fault would
# never take effect. Its /ready reports a database field when one is set.
POD="$(running_pod "$NS" "$SELECTOR")"
if [ -n "$POD" ]; then
  case "$(pod_get "$NS" "$POD" "${POD_PORT:-8080}" /ready || true)" in
    *'"database"'*) ;;
    *)
      echo "ERROR: $NS/$DEPLOY does not use a database: its image predates DATABASE_URL." >&2
      echo "  Rebuild it, then inject again: labctl app build $DEPLOY && labctl app deploy $DEPLOY" >&2
      echo "Undoing the change..." >&2
      bash "$SCRIPT_DIR/resolve.sh" >/dev/null 2>&1 || true
      exit 1
      ;;
  esac
fi

# The change: a bigger pool, started so that the pods that come up first take
# every connection. One pod starts alone and is given time to open its pool;
# the rest start after it, and find none left.
kubectl -n "$NS" scale "deploy/$DEPLOY" --replicas=0 >/dev/null
waited=0
while [ "$waited" -lt 60 ] && [ -n "$(kubectl -n "$NS" get pods -l "$SELECTOR" -o name 2>/dev/null || true)" ]; do
  sleep 2
  waited=$((waited + 2))
done
kubectl -n "$NS" set env "deploy/$DEPLOY" "DB_POOL_SIZE=$POOL" >/dev/null
kubectl -n "$NS" scale "deploy/$DEPLOY" --replicas=1 >/dev/null
kubectl -n "$NS" rollout status "deploy/$DEPLOY" --timeout=120s >/dev/null 2>&1 || true

# The server keeps superuser_reserved_connections back for superusers, so the
# first pod has every slot the app can use once that many short of the limit.
RESERVED="$(psql_primary 'show superuser_reserved_connections' 2>/dev/null || true)"
case "$RESERVED" in '' | *[!0-9]*) RESERVED=3 ;; esac

# wait_for_full_pool - wait until the app's sessions take every slot it can
# use. The count leaves out this probe's own session, which closes at once.
wait_for_full_pool() {
  waited=0
  while [ "$waited" -lt 150 ]; do
    USED="$(psql_primary "select count(*) from pg_stat_activity where backend_type = 'client backend' and pid <> pg_backend_pid()" 2>/dev/null || true)"
    case "$USED" in
      '' | *[!0-9]*) ;;
      *) [ "$USED" -lt $((MAX - RESERVED)) ] || return 0 ;;
    esac
    sleep 3
    waited=$((waited + 3))
  done
}

# wait_for_failing_pod - succeed once a request to some pod fails.
# FAULT_WAIT_SECONDS=0 skips the wait.
wait_for_failing_pod() {
  [ "${FAULT_WAIT_SECONDS:-60}" -gt 0 ] || return 0
  waited=0
  while [ "$waited" -lt "${FAULT_WAIT_SECONDS:-60}" ]; do
    for pod in $(serving_pods); do
      pod_get_ok "$NS" "$pod" "${POD_PORT:-8080}" "/" || return 0
    done
    sleep 3
    waited=$((waited + 3))
  done
  return 1
}

# Other sessions (the operator, metrics scrapes) come and go, so a later pod
# can still find a slot that came free. Then the later pods go and the first
# pod is given time to take it back, a few times at most.
attempt=1
while :; do
  wait_for_full_pool
  kubectl -n "$NS" scale "deploy/$DEPLOY" --replicas="$REPLICAS" >/dev/null
  kubectl -n "$NS" rollout status "deploy/$DEPLOY" --timeout=120s >/dev/null 2>&1 || true
  if [ "$attempt" -eq 1 ]; then
    # Requests make the failures visible on the dashboards and fire the page.
    SVC_PORT="$(kubectl -n "$NS" get svc "$DEPLOY" -o 'jsonpath={.spec.ports[0].port}' 2>/dev/null || true)"
    TRAFFIC_PROFILE=steady \
      TRAFFIC_TARGET="http://$DEPLOY.$NS.svc.cluster.local:${SVC_PORT:-8080}/" \
      TRAFFIC_RPS="${FAULT_RPS:-10}" \
      TRAFFIC_DURATION="${FAULT_DURATION:-30m}" \
      bash "$PROJECT_ROOT/src/services/traffic/start.sh" >/dev/null 2>&1 ||
      echo "Note: traffic generator not started - run 'labctl traffic start --app $DEPLOY' to see the errors."
  fi
  if wait_for_failing_pod || [ "$attempt" -ge "${FAULT_ATTEMPTS:-3}" ]; then
    break
  fi
  attempt=$((attempt + 1))
  kubectl -n "$NS" scale "deploy/$DEPLOY" --replicas=1 >/dev/null
  waited=0
  while [ "$waited" -lt 60 ] && [ "$(serving_pods | wc -l | tr -d ' ')" -gt 1 ]; do
    sleep 2
    waited=$((waited + 2))
  done
done
echo "Done."
