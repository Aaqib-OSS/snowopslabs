#!/usr/bin/env bash
# Passes (exit 0) when the fault is resolved: the release has rolled out, and
# every pod has a bound claim mounted where the release keeps its uploads.
#
# It grades the outcome, so a claim made again with another class, a new claim
# and a class of the missing name all pass. Taking the volume away, swapping it
# for one that goes away with the pod, or rolling back starts the pods and
# drops the storage the release needs, so those fail.
set -euo pipefail
NS="${TARGET_NAMESPACE:-go-api}"
DEPLOY="${TARGET_WORKLOAD:-go-api}"
FAULT="pvc-pending"
LIB="$(cd "$(dirname "$0")/../../_lib" && pwd)"
# shellcheck source=incidents/_lib/assert.sh
. "$LIB/assert.sh"
# shellcheck source=incidents/_lib/state.sh
. "$LIB/state.sh"
# shellcheck source=incidents/_lib/workload.sh
. "$LIB/workload.sh"

assert_scaled_up "$NS" "$DEPLOY"

recorded=0
fault_recorded "$FAULT" || recorded=$?
if [ "$recorded" -eq 2 ]; then
  echo "FAIL: could not read the state of the lab. Is the cluster reachable? kubectl get nodes" >&2
  exit 1
fi

ORIG_REPLICAS="$(fault_state_get "$FAULT" replicas)"
case "$ORIG_REPLICAS" in '' | *[!0-9]*) ORIG_REPLICAS=1 ;; esac
if [ "$DESIRED_REPLICAS" -lt "$ORIG_REPLICAS" ]; then
  echo "FAIL: $NS/$DEPLOY is scaled to $DESIRED_REPLICAS replicas, below the $ORIG_REPLICAS it ran with." >&2
  echo "  Restore it: kubectl -n $NS scale deploy $DEPLOY --replicas=$ORIG_REPLICAS" >&2
  exit 1
fi

SELECTOR="$(workload_selector "$NS" "$DEPLOY")"
SELECTOR="${SELECTOR:-app.kubernetes.io/name=$DEPLOY}"
if ! WAITING="$(kubectl -n "$NS" get pods -l "$SELECTOR" --field-selector=status.phase=Pending,spec.nodeName= -o name 2>/dev/null)"; then
  echo "FAIL: could not list the pods of $NS/$DEPLOY. Is the cluster reachable?" >&2
  exit 1
fi
if [ -n "$WAITING" ]; then
  echo "FAIL: the release has not rolled out: $(printf '%s\n' "$WAITING" | sed 's|^pod/||' | tr '\n' ' ')has no node." >&2
  echo "  Its events say what it waits for. Stuck? '${LAB_HINT_COMMAND:-labctl incident hint}' walks you in.${LAB_HINT_COST:+ Each hint costs ${LAB_HINT_COST}% of the score.}" >&2
  exit 1
fi
assert_workload_healthy "$NS" "$DEPLOY"

# With no record there is no release to compare with: a healthy rollout is the answer.
if [ "$recorded" -ne 0 ]; then
  echo "OK: $NS/$DEPLOY has rolled out, $DESIRED_REPLICAS/$DESIRED_REPLICAS replicas ready."
  exit 0
fi

DIR="$(fault_state_get "$FAULT" mount-dir)"
VOLUME="$(kubectl -n "$NS" get deploy "$DEPLOY" \
  -o 'jsonpath={range .spec.template.spec.containers[0].volumeMounts[*]}{.name}{"|"}{.mountPath}{"\n"}{end}' 2>/dev/null |
  awk -F'|' -v d="${DIR%/}" '{ sub(/\/$/, "", $2) } $2 == d { print $1; exit }' || true)"
if [ -z "$VOLUME" ]; then
  echo "FAIL: $NS/$DEPLOY runs, but nothing is mounted at $DIR, where the release keeps its uploads." >&2
  echo "  The release needs that storage. Mount a claim there again." >&2
  exit 1
fi
CLAIM="$(kubectl -n "$NS" get deploy "$DEPLOY" \
  -o "jsonpath={.spec.template.spec.volumes[?(@.name==\"$VOLUME\")].persistentVolumeClaim.claimName}" 2>/dev/null || true)"
if [ -z "$CLAIM" ]; then
  echo "FAIL: the volume at $DIR is not a PersistentVolumeClaim, so uploads are lost when the pod is replaced." >&2
  echo "  The release needs storage that outlives its pods." >&2
  exit 1
fi
PHASE="$(kubectl -n "$NS" get pvc "$CLAIM" -o 'jsonpath={.status.phase}' 2>/dev/null || true)"
if [ "$PHASE" != Bound ]; then
  echo "FAIL: the claim $CLAIM is ${PHASE:-missing}, not Bound, so no volume is behind it." >&2
  echo "  Look at it: kubectl -n $NS describe pvc $CLAIM" >&2
  exit 1
fi

echo "OK: $NS/$DEPLOY has rolled out with the claim $CLAIM bound and mounted at $DIR."
