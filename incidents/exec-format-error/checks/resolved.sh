#!/usr/bin/env bash
# Passes (exit 0) when the fault is resolved: the rollout is complete, not
# paused, at its original size, and no pod is crash-looping.
set -euo pipefail
NS="${TARGET_NAMESPACE:-go-api}"
DEPLOY="${TARGET_WORKLOAD:-go-api}"
FAULT="exec-format-error"
LIB="$(cd "$(dirname "$0")/../../_lib" && pwd)"

# shellcheck source=incidents/_lib/assert.sh
. "$LIB/assert.sh"
# shellcheck source=incidents/_lib/state.sh
. "$LIB/state.sh"
# shellcheck source=incidents/_lib/workload.sh
. "$LIB/workload.sh"

assert_scaled_up "$NS" "$DEPLOY"

# Scaling below the original size also hides the crash, so the recorded count
# is a floor. With no record the check asks only for one replica.
ORIG_REPLICAS="$(fault_state_get "$FAULT" replicas)"
case "$ORIG_REPLICAS" in '' | *[!0-9]*) ORIG_REPLICAS=1 ;; esac
if [ "$DESIRED_REPLICAS" -lt "$ORIG_REPLICAS" ]; then
  echo "FAIL: $NS/$DEPLOY is scaled to $DESIRED_REPLICAS replicas, below the $ORIG_REPLICAS it ran with." >&2
  echo "  Restore it: kubectl -n $NS scale deploy $DEPLOY --replicas=$ORIG_REPLICAS" >&2
  exit 1
fi

if [ "$(kubectl -n "$NS" get deploy "$DEPLOY" -o 'jsonpath={.spec.paused}' 2>/dev/null || true)" = "true" ]; then
  echo "FAIL: the rollout of $NS/$DEPLOY is paused, so nothing new can start." >&2
  echo "  Resume it: kubectl -n $NS rollout resume deploy/$DEPLOY" >&2
  exit 1
fi

selector="$(workload_selector "$NS" "$DEPLOY")"
selector="${selector:-app.kubernetes.io/name=$DEPLOY}"

show_pods() {
  kubectl -n "$NS" get pods -l "$selector" --no-headers \
    -o 'custom-columns=POD:.metadata.name,READY:.status.containerStatuses[0].ready,REASON:.status.containerStatuses[0].state.waiting.reason,RESTARTS:.status.containerStatuses[0].restartCount' \
    2>/dev/null | sed 's/^/  /' >&2 || true
}

# A rollout is done when the controller has seen the latest spec and every
# replica is current and available, with no old pod left over.
counts="$(kubectl -n "$NS" get deploy "$DEPLOY" -o \
  'jsonpath={.metadata.generation}|{.status.observedGeneration}|{.spec.replicas}|{.status.replicas}|{.status.updatedReplicas}|{.status.availableReplicas}' \
  2>/dev/null || true)"
IFS='|' read -r generation observed desired total updated available <<EOF2
$counts
EOF2
if [ "${observed:-0}" != "${generation:-0}" ] ||
  [ "${total:-0}" != "$desired" ] || [ "${updated:-0}" != "$desired" ] || [ "${available:-0}" != "$desired" ]; then
  echo "FAIL: the rollout of $NS/$DEPLOY has not completed: ${updated:-0} updated, ${available:-0} available, ${total:-0} total, $desired wanted." >&2
  show_pods
  echo "  Stuck? '${LAB_HINT_COMMAND:-labctl incident hint}' walks you in.${LAB_HINT_COST:+ Each hint costs ${LAB_HINT_COST}% of the score.}" >&2
  exit 1
fi

stuck="$(kubectl -n "$NS" get pods -l "$selector" \
  -o 'jsonpath={range .items[*]}{.metadata.name}{" "}{.status.containerStatuses[*].state.waiting.reason}{"\n"}{end}' 2>/dev/null |
  awk '$2 ~ /^(CrashLoopBackOff|Error|StartError|RunContainerError|CreateContainerError)$/ { print $1 " " $2 }' || true)"
if [ -n "$stuck" ]; then
  echo "FAIL: a pod of $NS/$DEPLOY is still failing to run:" >&2
  printf '%s\n' "$stuck" | sed 's/^/  /' >&2
  exit 1
fi

echo "OK: $NS/$DEPLOY has rolled out, $available/$desired replicas available."
