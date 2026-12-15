#!/usr/bin/env bash
set -euo pipefail

NS="${TARGET_NAMESPACE:-go-api}"
DEPLOY="${TARGET_WORKLOAD:-go-api}"
FAULT="stale-upstream-ip"
MARK="labfault-$FAULT"
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
LIB="$(cd "$SCRIPT_DIR/../_lib" && pwd)"
PROJECT_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"
# shellcheck source=incidents/_lib/state.sh
. "$LIB/state.sh"

UPSTREAM="$(fault_state_get "$FAULT" upstream)"
ORIG_URL="$(fault_state_get "$FAULT" original-url)"
ORIG_RESOLVE="$(fault_state_get "$FAULT" original-resolve)"

if [ -z "$UPSTREAM" ]; then
  echo "No record of what the app was set to before - leaving its upstream settings in place."
  echo "  To stop it calling the upstream: kubectl -n $NS set env deploy/$DEPLOY UPSTREAM_URL- UPSTREAM_RESOLVE-"
else
  # The app goes back first, so nothing calls the upstream while it is removed.
  if [ "$ORIG_URL" = none ] || [ -z "$ORIG_URL" ]; then
    set -- UPSTREAM_URL-
  else
    set -- "UPSTREAM_URL=$ORIG_URL"
  fi
  if [ "$ORIG_RESOLVE" = none ] || [ -z "$ORIG_RESOLVE" ]; then
    set -- "$@" UPSTREAM_RESOLVE-
  else
    set -- "$@" "UPSTREAM_RESOLVE=$ORIG_RESOLVE"
  fi
  kubectl -n "$NS" set env "deploy/$DEPLOY" "$@" >/dev/null 2>&1 || true
  # A Service made as the fix routes to the same pods and goes with them.
  for svc in $(kubectl -n "$NS" get svc \
    -o "jsonpath={.items[?(@.spec.selector.app==\"$UPSTREAM\")].metadata.name}" 2>/dev/null || true); do
    kubectl -n "$NS" delete svc "$svc" --ignore-not-found >/dev/null 2>&1 || true
  done
  kubectl -n "$NS" delete deploy,svc "$UPSTREAM" --ignore-not-found >/dev/null 2>&1 || true
fi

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
