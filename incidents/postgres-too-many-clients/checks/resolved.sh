#!/usr/bin/env bash
# Passes (exit 0) when the fault is resolved: the app still uses the database,
# it still runs the replicas it needs, every pod answers "/" through a working
# connection, and the server has a free connection left.
#
# It grades the outcome, so a smaller pool and a higher max_connections both
# pass. Taking the database away, scaling to one pod and replacing only the
# pods that fail all leave a pod without a connection, or the app without a
# database, and fail.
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
  echo "  Stuck? 'labctl incident hint' walks you in." >&2
  exit 1
fi

# The server must have room left: a pod can answer from a few connections
# while the rest of the pool is still refused.
PRIMARY="$(kubectl -n "$PG_NS" get cluster "$PG_CLUSTER" -o 'jsonpath={.status.currentPrimary}' 2>/dev/null || true)"
COUNTS=""
PSQL_OUT=""
if [ -n "$PRIMARY" ]; then
  if PSQL_OUT="$(kubectl -n "$PG_NS" exec "$PRIMARY" -c postgres -- psql -U postgres -tAc \
    "select count(*) filter (where backend_type = 'client backend' and pid <> pg_backend_pid()), current_setting('max_connections'), current_setting('superuser_reserved_connections') from pg_stat_activity" 2>&1)"; then
    COUNTS="$(printf '%s' "$PSQL_OUT" | tr -d ' \r')"
  fi
fi
USED="$(printf '%s' "$COUNTS" | awk -F'|' '{ print $1 }')"
MAX="$(printf '%s' "$COUNTS" | awk -F'|' '{ print $2 }')"
RESERVED="$(printf '%s' "$COUNTS" | awk -F'|' '{ print $3 }')"
for n in "$USED" "$MAX" "$RESERVED"; do
  case "$n" in
    '' | *[!0-9]*)
      # A server with every slot taken, the reserved ones too, refuses even
      # the superuser this check connects as.
      case "$PSQL_OUT" in
        *"too many clients"* | *53300*)
          echo "FAIL: Postgres refused even a superuser connection: every slot it has, the reserved ones too, is in use." >&2
          exit 1
          ;;
      esac
      echo "FAIL: could not read the connection counts from the Postgres primary of $PG_CLUSTER in $PG_NS." >&2
      echo "  Is the database Ready? kubectl -n $PG_NS get cluster $PG_CLUSTER" >&2
      exit 1
      ;;
  esac
done
LIMIT=$((MAX - RESERVED))
if [ "$USED" -ge "$LIMIT" ]; then
  echo "FAIL: Postgres has $USED connections in use out of the $LIMIT it gives clients: nothing is left for a new one." >&2
  echo "  Pods answer from the connections they got. The next pod, or the next rollout, finds none." >&2
  exit 1
fi
echo "OK: every pod of $NS/$DEPLOY answers through the database, with $USED of $LIMIT connections in use."
