#!/usr/bin/env bash
set -euo pipefail

NS="${TARGET_NAMESPACE:-go-api}"
DEPLOY="${TARGET_WORKLOAD:-go-api}"
FAULT="hpa-not-scaling"
MARK="labfault-$FAULT"
MON_NS="${MONITORING_NAMESPACE:-monitoring}"
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
LIB="$(cd "$SCRIPT_DIR/../_lib" && pwd)"
PROJECT_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"
# shellcheck source=incidents/_lib/state.sh
. "$LIB/state.sh"

deploy_get() {
  kubectl -n "$NS" get deploy "$DEPLOY" -o "jsonpath={$1}" 2>/dev/null || true
}

# put_back <requests|limits> <recorded value> - restore one CPU setting of the
# app's container. `set resources` cannot remove one, so that is a patch.
put_back() {
  now="$(deploy_get ".spec.template.spec.containers[0].resources.$1.cpu")"
  if [ "$2" = none ]; then
    [ -z "$now" ] || kubectl -n "$NS" patch deploy "$DEPLOY" --type=json \
      -p "[{\"op\":\"remove\",\"path\":\"/spec/template/spec/containers/0/resources/$1/cpu\"}]" >/dev/null || true
  elif [ "$now" != "$2" ]; then
    SET="$SET --$1=cpu=$2"
  fi
}

HPA="$(fault_state_get "$FAULT" autoscaler)"
if [ -z "$HPA" ]; then
  echo "No record of the original CPU settings, so $NS/$DEPLOY and its autoscaler are left as they are."
  echo "  To go back to the release before: kubectl -n $NS rollout undo deploy/$DEPLOY"
  echo "  To see the autoscaler: kubectl -n $NS describe hpa"
else
  # A fix the check accepts keeps the learner's own numbers. With no request and
  # no limit there are none to keep: that fix was made on the autoscaler, which
  # goes, so what the release removed comes back.
  CPU_NOW="$(deploy_get '.spec.template.spec.containers[0].resources.requests.cpu')$(deploy_get '.spec.template.spec.containers[0].resources.limits.cpu')"
  if [ -n "$CPU_NOW" ] && bash "$SCRIPT_DIR/checks/resolved.sh" >/dev/null 2>&1; then
    echo "CPU settings already fixed."
  else
    echo "Restoring $DEPLOY's CPU settings..."
    SET=""
    put_back limits "$(fault_state_get "$FAULT" original-limit)"
    put_back requests "$(fault_state_get "$FAULT" original-request)"
    if [ -n "$SET" ]; then
      container="$(deploy_get '.spec.template.spec.containers[0].name')"
      # shellcheck disable=SC2086 # deliberate word splitting: one or two flags
      kubectl -n "$NS" set resources "deploy/$DEPLOY" -c "${container:-$DEPLOY}" $SET >/dev/null || true
    fi
  fi

  # The app had no autoscaler before, so one made by hand goes as well. The
  # replica count it left goes back to what the app ran with.
  echo "Removing the autoscaler and the traffic..."
  for name in $(kubectl -n "$NS" get hpa \
    -o 'jsonpath={range .items[*]}{.spec.scaleTargetRef.name}{" "}{.metadata.name}{"\n"}{end}' 2>/dev/null |
    awk -v d="$DEPLOY" -v own="$HPA" '$1 == d && $2 != own { print $2 }' || true) "$HPA"; do
    kubectl -n "$NS" delete hpa "$name" --ignore-not-found >/dev/null 2>&1 || true
  done
  RAN_WITH="$(fault_state_get "$FAULT" min-replicas)"
  if [ -n "$RAN_WITH" ] && [ "$(deploy_get .spec.replicas)" != "$RAN_WITH" ]; then
    kubectl -n "$NS" scale "deploy/$DEPLOY" --replicas="$RAN_WITH" >/dev/null || true
  fi
  # This also stops a run the user started themselves.
  bash "$PROJECT_ROOT/src/services/traffic/stop.sh" >/dev/null 2>&1 || true
fi

fault_state_clear "$FAULT"
# Drop the labfault-* annotations an earlier drill may have left behind.
# shellcheck source=incidents/_lib/marks.sh
. "$LIB/marks.sh"
clear_marks "$NS" "$DEPLOY"
kubectl delete prometheusrule "$MARK" labfault-silent -n "$MON_NS" --ignore-not-found 2>/dev/null || true

echo "Waiting for the rollout to complete..."
kubectl -n "$NS" rollout status "deploy/$DEPLOY" --timeout=120s || true
echo "Resolved."
