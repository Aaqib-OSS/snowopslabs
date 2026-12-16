#!/usr/bin/env bash
set -euo pipefail

NS="${TARGET_NAMESPACE:-go-api}"
DEPLOY="${TARGET_WORKLOAD:-go-api}"
FAULT="liveness-checks-dependency"
MARK="labfault-$FAULT"
POLICY="db-maintenance-window"
PG_NS="${POSTGRES_NAMESPACE:-postgres}"
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
LIB="$(cd "$SCRIPT_DIR/../_lib" && pwd)"
PROJECT_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"
# shellcheck source=incidents/_lib/state.sh
. "$LIB/state.sh"

RECORDED="$(fault_state_get "$FAULT" policy)"
SECRET="$(fault_state_get "$FAULT" secret)"
SECRET_EXISTED="$(fault_state_get "$FAULT" secret-existed)"
ORIG_URL="$(fault_state_get "$FAULT" original-database-url)"
ORIG_URL_SECRET="$(fault_state_get "$FAULT" original-database-secret)"
ORIG_HEALTH="$(fault_state_get "$FAULT" original-health-check)"
ORIG_PROBE="$(fault_state_get "$FAULT" original-probe)"

# Everything the fault changed goes back to the recorded value, whatever the
# learner did to it since. Setting a value it already has changes nothing.
# Without a record nothing is known to put back, so nothing is touched.
if [ -z "$RECORDED" ]; then
  echo "No record of what the app was set to before - leaving its settings and any $POLICY policy in place."
  echo "  To restore it by hand: delete the policy, unset HEALTH_CHECK_DATABASE and put the liveness probe back:"
  echo "    kubectl -n $PG_NS delete networkpolicy $POLICY"
  echo "    kubectl -n $NS set env deploy/$DEPLOY HEALTH_CHECK_DATABASE-"
else
  echo "Removing the maintenance policy..."
  kubectl delete networkpolicy "$RECORDED" -n "$PG_NS" --ignore-not-found >/dev/null 2>&1 || true

  if [ -n "$ORIG_URL_SECRET" ]; then
    kubectl -n "$NS" set env "deploy/$DEPLOY" "--from=secret/$ORIG_URL_SECRET" --keys=DATABASE_URL >/dev/null 2>&1 || true
  elif [ "$ORIG_URL" = none ] || [ -z "$ORIG_URL" ]; then
    kubectl -n "$NS" set env "deploy/$DEPLOY" DATABASE_URL- >/dev/null 2>&1 || true
  else
    kubectl -n "$NS" set env "deploy/$DEPLOY" "DATABASE_URL=$ORIG_URL" >/dev/null 2>&1 || true
  fi
  if [ "$ORIG_HEALTH" = none ] || [ -z "$ORIG_HEALTH" ]; then
    kubectl -n "$NS" set env "deploy/$DEPLOY" HEALTH_CHECK_DATABASE- >/dev/null 2>&1 || true
  else
    kubectl -n "$NS" set env "deploy/$DEPLOY" "HEALTH_CHECK_DATABASE=$ORIG_HEALTH" >/dev/null 2>&1 || true
  fi
  # The whole probe is put back, so it returns even if it was deleted or
  # rewritten.
  if [ "$ORIG_PROBE" = none ] || [ -z "$ORIG_PROBE" ]; then
    kubectl -n "$NS" patch deploy "$DEPLOY" --type=json \
      -p '[{"op":"remove","path":"/spec/template/spec/containers/0/livenessProbe"}]' >/dev/null 2>&1 || true
  else
    kubectl -n "$NS" patch deploy "$DEPLOY" --type=json \
      -p "[{\"op\":\"add\",\"path\":\"/spec/template/spec/containers/0/livenessProbe\",\"value\":$ORIG_PROBE}]" >/dev/null 2>&1 || true
  fi
  # A Secret that was there before the fault is somebody's and stays.
  if [ "$SECRET_EXISTED" = no ] && [ -n "$SECRET" ]; then
    kubectl -n "$NS" delete secret "$SECRET" --ignore-not-found >/dev/null 2>&1 || true
  fi
fi

fault_state_clear "$FAULT"
# Drop the labfault-* annotations an earlier drill may have left behind.
# shellcheck source=incidents/_lib/marks.sh
. "$LIB/marks.sh"
clear_marks "$NS" "$DEPLOY"

MON_NS="${MONITORING_NAMESPACE:-monitoring}"
kubectl delete prometheusrule "$MARK" labfault-silent -n "$MON_NS" --ignore-not-found 2>/dev/null || true

# inject.sh started the load that shows the outage, so resolve stops it. This
# also stops a run the user started themselves.
echo "Stopping the traffic generator this fault started..."
bash "$PROJECT_ROOT/src/services/traffic/stop.sh" >/dev/null 2>&1 || true

echo "Waiting for the rollout to complete..."
kubectl -n "$NS" rollout status "deploy/$DEPLOY" --timeout=120s || true
echo "Resolved."
