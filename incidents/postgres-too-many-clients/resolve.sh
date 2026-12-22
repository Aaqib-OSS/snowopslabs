#!/usr/bin/env bash
set -euo pipefail

NS="${TARGET_NAMESPACE:-go-api}"
DEPLOY="${TARGET_WORKLOAD:-go-api}"
FAULT="postgres-too-many-clients"
MARK="labfault-$FAULT"
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
LIB="$(cd "$SCRIPT_DIR/../_lib" && pwd)"
PROJECT_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"
# shellcheck source=incidents/_lib/state.sh
. "$LIB/state.sh"
# shellcheck source=incidents/_lib/participants.sh
. "$LIB/participants.sh"

SECRET="$(fault_state_get "$FAULT" secret)"
SECRET_EXISTED="$(fault_state_get "$FAULT" secret-existed)"
ORIG_URL="$(fault_state_get "$FAULT" original-database-url)"
ORIG_URL_SECRET="$(fault_state_get "$FAULT" original-database-secret)"
ORIG_POOL="$(fault_state_get "$FAULT" original-pool)"
ORIG_REPLICAS="$(fault_state_get "$FAULT" original-replicas)"
ROLE="$(fault_state_get "$FAULT" role)"
ORIG_ROLE_LIMIT="$(fault_state_get "$FAULT" original-role-limit)"

# The database is a platform component and is left as it is: only the app's
# own settings, the Secret this fault made, the replica count and the app's
# role connection limit go back.
if [ -n "$ROLE" ] && [ -n "$ORIG_ROLE_LIMIT" ]; then
  PG_NS="${POSTGRES_NAMESPACE:-postgres}"
  PG_CLUSTER="${POSTGRES_CLUSTER:-lab-postgres}"
  PRIMARY="$(kubectl -n "$PG_NS" get cluster "$PG_CLUSTER" -o 'jsonpath={.status.currentPrimary}' 2>/dev/null || true)"
  if [ -z "$PRIMARY" ] || ! kubectl -n "$PG_NS" exec "$PRIMARY" -c postgres -- psql -U postgres -tAc \
    "ALTER ROLE \"$ROLE\" CONNECTION LIMIT $ORIG_ROLE_LIMIT" >/dev/null 2>&1; then
    echo "Could not put the connection limit of role $ROLE back to $ORIG_ROLE_LIMIT (-1 means none)."
    echo "  Set it from the primary: ALTER ROLE \"$ROLE\" CONNECTION LIMIT $ORIG_ROLE_LIMIT"
  fi
fi
if [ -z "$SECRET" ]; then
  echo "No record of what the app was set to before - leaving its database settings in place."
  echo "  To take the app off the database: kubectl -n $NS set env deploy/$DEPLOY DATABASE_URL- DB_POOL_SIZE-"
else
  if [ -n "$ORIG_URL_SECRET" ]; then
    kubectl -n "$NS" set env "deploy/$DEPLOY" "--from=secret/$ORIG_URL_SECRET" --keys=DATABASE_URL >/dev/null 2>&1 || true
  elif [ "$ORIG_URL" = none ]; then
    kubectl -n "$NS" set env "deploy/$DEPLOY" DATABASE_URL- >/dev/null 2>&1 || true
  else
    kubectl -n "$NS" set env "deploy/$DEPLOY" "DATABASE_URL=$ORIG_URL" >/dev/null 2>&1 || true
  fi
  if [ "$ORIG_POOL" = none ] || [ -z "$ORIG_POOL" ]; then
    kubectl -n "$NS" set env "deploy/$DEPLOY" DB_POOL_SIZE- >/dev/null 2>&1 || true
  else
    kubectl -n "$NS" set env "deploy/$DEPLOY" "DB_POOL_SIZE=$ORIG_POOL" >/dev/null 2>&1 || true
  fi
  if [ -n "$ORIG_REPLICAS" ]; then
    kubectl -n "$NS" scale "deploy/$DEPLOY" "--replicas=$ORIG_REPLICAS" >/dev/null 2>&1 || true
  fi
  # A Secret that was there before the fault is somebody's and stays.
  if [ "$SECRET_EXISTED" = no ]; then
    kubectl -n "$NS" delete secret "$SECRET" --ignore-not-found >/dev/null 2>&1 || true
  fi
fi

revoke_participants "${POSTGRES_NAMESPACE:-postgres}"
fault_state_clear "$FAULT"
# Drop the labfault-* annotations an earlier drill may have left behind.
# shellcheck source=incidents/_lib/marks.sh
. "$LIB/marks.sh"
clear_marks "$NS" "$DEPLOY"

MON_NS="${MONITORING_NAMESPACE:-monitoring}"
kubectl delete prometheusrule "$MARK" labfault-silent -n "$MON_NS" --ignore-not-found 2>/dev/null || true

# inject.sh started the load that shows the errors, so resolve stops it. This
# also stops a run the user started themselves.
echo "Stopping the traffic generator this fault started..."
bash "$PROJECT_ROOT/src/services/traffic/stop.sh" >/dev/null 2>&1 || true

echo "Waiting for the rollout to complete..."
kubectl -n "$NS" rollout status "deploy/$DEPLOY" --timeout=120s || true
echo "Resolved."
