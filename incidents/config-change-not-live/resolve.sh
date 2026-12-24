#!/usr/bin/env bash
set -euo pipefail

NS="${TARGET_NAMESPACE:-go-api}"
DEPLOY="${TARGET_WORKLOAD:-go-api}"
FAULT="config-change-not-live"
MARK="labfault-$FAULT"
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
LIB="$(cd "$SCRIPT_DIR/../_lib" && pwd)"
PROJECT_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"
MON_NS="${MONITORING_NAMESPACE:-monitoring}"
# shellcheck source=incidents/_lib/state.sh
. "$LIB/state.sh"
# shellcheck source=incidents/_lib/workload.sh
. "$LIB/workload.sh"

UPSTREAM="$(fault_state_get "$FAULT" upstream)"
ORIG_URL="$(fault_state_get "$FAULT" original-url)"
CONFIG="$(fault_state_get "$FAULT" settings)"
CONFIGS_BEFORE="$(fault_state_get "$FAULT" configs-before)"

if [ -z "$UPSTREAM" ]; then
  echo "No record of what the app was set to before - leaving its upstream settings in place."
  echo "  To stop it calling the upstream: kubectl -n $NS set env deploy/$DEPLOY UPSTREAM_URL-"
else
  # The ConfigMaps the app reads now: a hand fix may have pointed it at a new one.
  READS="$(kubectl -n "$NS" get deploy "$DEPLOY" -o 'jsonpath={range .spec.template.spec.containers[*]}{.env[*].valueFrom.configMapKeyRef.name}{" "}{.envFrom[*].configMapRef.name}{" "}{end}' 2>/dev/null || true)"

  # With no list of the ConfigMaps from before, only the fault's own one goes.
  [ -n "$CONFIGS_BEFORE" ] || READS=""

  # The app goes back first, so nothing reads the settings while they are removed.
  NAMED="$(kubectl -n "$NS" get deploy "$DEPLOY" -o 'jsonpath={range .spec.template.spec.containers[0].envFrom[*]}{.configMapRef.name}{"\n"}{end}' 2>/dev/null || true)"
  for i in $(printf '%s\n' "$NAMED" | awk -v before=" $CONFIGS_BEFORE " -v own="$CONFIG" \
    '$1 == own || ($1 != "" && before !~ /^ *$/ && index(before, " " $1 " ") == 0) { print NR - 1 }' | sort -rn); do
    kubectl -n "$NS" patch deploy "$DEPLOY" --type=json \
      -p "[{\"op\":\"remove\",\"path\":\"/spec/template/spec/containers/0/envFrom/$i\"}]" >/dev/null 2>&1 || true
  done
  # inject.sh changes the first container only, and another may have its own value.
  CONTAINER="$(kubectl -n "$NS" get deploy "$DEPLOY" -o 'jsonpath={.spec.template.spec.containers[0].name}' 2>/dev/null || true)"
  if [ "$ORIG_URL" = none ] || [ -z "$ORIG_URL" ]; then
    kubectl -n "$NS" set env "deploy/$DEPLOY" -c "$CONTAINER" UPSTREAM_URL- >/dev/null 2>&1 || true
  else
    kubectl -n "$NS" set env "deploy/$DEPLOY" -c "$CONTAINER" "UPSTREAM_URL=$ORIG_URL" >/dev/null 2>&1 || true
  fi

  restore_replicas "$NS" "$DEPLOY" "$(fault_state_get "$FAULT" replicas)"
  # A ConfigMap the app had before the move is not the fault's to delete.
  for cm in $CONFIG $READS; do
    case " $CONFIGS_BEFORE " in
      *" $cm "*) ;;
      *) kubectl -n "$NS" delete configmap "$cm" --ignore-not-found >/dev/null 2>&1 || true ;;
    esac
  done
  # A Service made as the fix routes to the same pods and goes with them.
  for svc in $(kubectl -n "$NS" get svc \
    -o "jsonpath={.items[?(@.spec.selector.app==\"$UPSTREAM\")].metadata.name}" 2>/dev/null || true); do
    kubectl -n "$NS" delete svc "$svc" --ignore-not-found >/dev/null 2>&1 || true
  done
  kubectl -n "$NS" delete deploy "$UPSTREAM" --ignore-not-found >/dev/null 2>&1 || true
fi

fault_state_clear "$FAULT"
# Drop the labfault-* annotations an earlier drill may have left behind.
# shellcheck source=incidents/_lib/marks.sh
. "$LIB/marks.sh"
clear_marks "$NS" "$DEPLOY"
kubectl delete prometheusrule "$MARK" labfault-silent -n "$MON_NS" --ignore-not-found 2>/dev/null || true

# inject.sh started the load that shows the errors, so resolve stops it. This
# also stops a run the user started themselves.
echo "Stopping the traffic generator this fault started..."
bash "$PROJECT_ROOT/src/services/traffic/stop.sh" >/dev/null 2>&1 || true

echo "Waiting for the rollout to complete..."
kubectl -n "$NS" rollout status "deploy/$DEPLOY" --timeout=120s || true
echo "Resolved."
