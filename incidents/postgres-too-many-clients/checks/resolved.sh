#!/usr/bin/env bash
# Passes (exit 0) when the fault is resolved: the app still uses the database,
# it still runs the replicas it needs, every pod answers "/" through a working
# connection, the app's role keeps the connection limit the fault set, and the
# pool times the replicas fits under it.
#
# Raising or removing the role's limit, taking the database away, scaling to
# one pod and replacing only the pods that fail all leave a pod without a
# connection, the quota changed, or the app without a database, and fail.
set -euo pipefail
NS="${TARGET_NAMESPACE:-go-api}"
DEPLOY="${TARGET_WORKLOAD:-go-api}"
FAULT="postgres-too-many-clients"
PG_NS="${POSTGRES_NAMESPACE:-postgres}"
PG_CLUSTER="${POSTGRES_CLUSTER:-lab-postgres}"
REQUESTS_PER_POD=5

LIB="$(cd "$(dirname "$0")/../../_lib" && pwd)"
# shellcheck source=/dev/null
. "$LIB/assert.sh"
# shellcheck source=/dev/null
. "$LIB/state.sh"
# shellcheck source=/dev/null
. "$LIB/workload.sh"

assert_workload_healthy "$NS" "$DEPLOY"

HAS_DB="$(kubectl -n "$NS" get deploy "$DEPLOY" \
  -o 'jsonpath={.spec.template.spec.containers[0].env[?(@.name=="DATABASE_URL")].name}' 2>/dev/null || true)"
if [ -z "$HAS_DB" ]; then
  echo "FAIL: $NS/$DEPLOY no longer has a DATABASE_URL, so it does not use the database." >&2
  echo "  The app needs its database. Put the setting back and fix what stops the pods connecting." >&2
  exit 1
fi

WANT="$(fault_state_get "$FAULT" original-replicas)"
case "$WANT" in '' | *[!0-9]*) WANT=1 ;; esac
[ "$WANT" -ge 2 ] || WANT=2
if [ "$DESIRED_REPLICAS" -lt "$WANT" ]; then
  echo "FAIL: $NS/$DEPLOY runs $DESIRED_REPLICAS replica(s) and needs at least $WANT." >&2
  echo "  Fewer pods hide the problem without fixing it. Scale back: kubectl -n $NS scale deploy/$DEPLOY --replicas=$WANT" >&2
  exit 1
fi

SELECTOR="$(workload_selector "$NS" "$DEPLOY")"
PORT="$(kubectl -n "$NS" get deploy "$DEPLOY" -o 'jsonpath={.spec.template.spec.containers[0].ports[0].containerPort}' 2>/dev/null || true)"
PODS="$(kubectl -n "$NS" get pods -l "$SELECTOR" --field-selector=status.phase=Running \
  -o 'jsonpath={range .items[*]}{.metadata.name} {.metadata.deletionTimestamp}{"\n"}{end}' 2>/dev/null |
  awk 'NF == 1 { print $1 }' || true)"
if [ -z "$PODS" ]; then
  echo "FAIL: no pod of $NS/$DEPLOY is running to try a request on." >&2
  exit 1
fi

# Every pod is asked, several times: a pod that has a connection answers all of
# them, and one that has none answers none.
BAD=""
for pod in $PODS; do
  i=0
  while [ "$i" -lt "$REQUESTS_PER_POD" ]; do
    if ! BODY="$(pod_get "$NS" "$pod" "${PORT:-8080}" "/")"; then
      BAD="$BAD $pod"
      break
    fi
    # A 200 counts only if the query ran: an image without database mode
    # answers without one.
    case "$BODY" in
      *'"database":"ok"'*) ;;
      *)
        echo "FAIL: $pod answers without querying the database, so the app is not using one." >&2
        echo "  Its image predates DATABASE_URL. Rebuild it: labctl app build $DEPLOY && labctl app deploy $DEPLOY" >&2
        exit 1
        ;;
    esac
    i=$((i + 1))
  done
done
if [ -n "$BAD" ]; then
  echo "FAIL: requests to / fail on:$BAD" >&2
  echo "  Other pods of $NS/$DEPLOY answer them, so every one has to be fixed, not only replaced." >&2
  echo "  Stuck? '${LAB_HINT_COMMAND:-labctl incident hint}' walks you in.${LAB_HINT_COST:+ Each hint costs ${LAB_HINT_COST}% of the score.}" >&2
  exit 1
fi

# The role's connection limit is the DBA's quota for this service. It has to
# be as the fault left it (not removed, not raised), and the pool times the
# replicas has to fit under it.
ROLE="$(kubectl -n "$PG_NS" get secret "$PG_CLUSTER-app" -o 'go-template={{.data.username | base64decode}}' 2>/dev/null || true)"
PRIMARY="$(kubectl -n "$PG_NS" get cluster "$PG_CLUSTER" -o 'jsonpath={.status.currentPrimary}' 2>/dev/null || true)"
LIMIT=""
if [ -n "$ROLE" ] && [ -n "$PRIMARY" ]; then
  LIMIT="$(kubectl -n "$PG_NS" exec "$PRIMARY" -c postgres -- psql -U postgres -tAc \
    "select rolconnlimit from pg_roles where rolname = '$ROLE'" 2>/dev/null | tr -d ' \r' || true)"
fi
case "$LIMIT" in
  '' | *[!0-9-]* | -)
    echo "FAIL: could not read the connection limit of the app's database role from the Postgres primary of $PG_CLUSTER in $PG_NS." >&2
    echo "  Is the database Ready? kubectl -n $PG_NS get cluster $PG_CLUSTER" >&2
    exit 1
    ;;
esac
QUOTA="$(fault_state_get "$FAULT" role-limit)"
case "$QUOTA" in '' | *[!0-9]*) QUOTA="" ;; esac
if [ "$LIMIT" -lt 0 ]; then
  echo "FAIL: the connection limit of role $ROLE has been removed: the quota is the DBA's, not the app's to lift." >&2
  echo "  Size the app to the quota instead: DB_POOL_SIZE times the replicas has to fit under it." >&2
  exit 1
fi
if [ -n "$QUOTA" ] && [ "$LIMIT" -gt "$QUOTA" ]; then
  echo "FAIL: the connection limit of role $ROLE was raised to $LIMIT from $QUOTA: the quota is the DBA's, not the app's to lift." >&2
  echo "  Size the app to the quota instead: DB_POOL_SIZE times the replicas has to fit under it." >&2
  exit 1
fi

POOL="$(kubectl -n "$NS" get deploy "$DEPLOY" \
  -o 'jsonpath={.spec.template.spec.containers[0].env[?(@.name=="DB_POOL_SIZE")].value}' 2>/dev/null || true)"
case "$POOL" in
  '' | *[!0-9]*)
    echo "FAIL: $NS/$DEPLOY has no numeric DB_POOL_SIZE, so what it asks the database for cannot be told." >&2
    echo "  Set it: kubectl -n $NS set env deploy/$DEPLOY DB_POOL_SIZE=<connections per pod>" >&2
    exit 1
    ;;
esac
if [ $((POOL * DESIRED_REPLICAS)) -gt "$LIMIT" ]; then
  echo "FAIL: requests work now, but $DESIRED_REPLICAS pods with a pool of $POOL ask for $((POOL * DESIRED_REPLICAS)) connections; role $ROLE may open $LIMIT." >&2
  echo "  Pods answer from the connections they got. The next pod, or the next rollout, finds none." >&2
  exit 1
fi
echo "OK: every pod of $NS/$DEPLOY answers through the database, and $DESIRED_REPLICAS pods of $POOL connections fit the $LIMIT its role may open."
