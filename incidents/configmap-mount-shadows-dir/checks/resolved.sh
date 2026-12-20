#!/usr/bin/env bash
# Passes (exit 0) when the fault is resolved: the rollout is complete, every pod
# answers /health, the settings ConfigMap is still mounted into the container
# with its file present, and what the image keeps in the mounted directory is
# still there. Deleting the ConfigMap or the mount hides the symptom and fails.
set -euo pipefail
NS="${TARGET_NAMESPACE:-go-api}"
DEPLOY="${TARGET_WORKLOAD:-go-api}"
FAULT="configmap-mount-shadows-dir"
LIB="$(cd "$(dirname "$0")/../../_lib" && pwd)"

# shellcheck source=incidents/_lib/assert.sh
. "$LIB/assert.sh"
# shellcheck source=incidents/_lib/state.sh
. "$LIB/state.sh"
# shellcheck source=incidents/_lib/workload.sh
. "$LIB/workload.sh"

assert_scaled_up "$NS" "$DEPLOY"

# Scaling below the original size also hides the failing pod, so the recorded
# count is a floor. With no record the check asks only for one replica.
ORIG_REPLICAS="$(fault_state_get "$FAULT" replicas)"
case "$ORIG_REPLICAS" in '' | *[!0-9]*) ORIG_REPLICAS=1 ;; esac
if [ "$DESIRED_REPLICAS" -lt "$ORIG_REPLICAS" ]; then
  echo "FAIL: $NS/$DEPLOY is scaled to $DESIRED_REPLICAS replicas, below the $ORIG_REPLICAS it ran with." >&2
  echo "  Restore it: kubectl -n $NS scale deploy $DEPLOY --replicas=$ORIG_REPLICAS" >&2
  exit 1
fi

CONFIG="$(fault_state_get "$FAULT" settings-configmap)"
KEY="$(fault_state_get "$FAULT" config-key)"
KNOWN="$(fault_state_get "$FAULT" known-file)"
DIR="$(fault_state_get "$FAULT" mount-dir)"
KEY="${KEY:-config.yaml}"

# The settings were asked for, so they have to arrive: the ConfigMap stays.
if [ -n "$CONFIG" ] && ! kubectl -n "$NS" get cm "$CONFIG" >/dev/null 2>&1; then
  echo "FAIL: the ConfigMap $NS/$CONFIG is gone, so the settings it held are not delivered." >&2
  echo "  The change was needed. Put the settings back and mount them without breaking the app." >&2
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

# With no record there is no fault to compare with: a healthy rollout is the answer.
if [ -z "$CONFIG" ]; then
  echo "OK: $NS/$DEPLOY has rolled out, $available/$desired replicas available."
  exit 0
fi

# Where the Deployment delivers the ConfigMap: the volume that reads it and
# the container's mount of that volume.
VOLUME="$(kubectl -n "$NS" get deploy "$DEPLOY" \
  -o 'jsonpath={range .spec.template.spec.volumes[*]}{.name}{"|"}{.configMap.name}{"\n"}{end}' 2>/dev/null |
  awk -F'|' -v cm="$CONFIG" '$2 == cm { print $1; exit }' || true)"
if [ -z "$VOLUME" ]; then
  echo "FAIL: $NS/$DEPLOY no longer mounts the ConfigMap $CONFIG." >&2
  echo "  Removing the mount makes the pod start but drops the settings. Mount them without hiding the app's files." >&2
  exit 1
fi
MOUNT="$(kubectl -n "$NS" get deploy "$DEPLOY" \
  -o 'jsonpath={range .spec.template.spec.containers[0].volumeMounts[*]}{.name}{"|"}{.mountPath}{"|"}{.subPath}{"\n"}{end}' 2>/dev/null |
  awk -F'|' -v v="$VOLUME" '$1 == v { print $2 "|" $3; exit }' || true)"
if [ -z "$MOUNT" ]; then
  echo "FAIL: the volume $VOLUME of $CONFIG is not mounted into the container of $NS/$DEPLOY." >&2
  echo "  Mount it, without covering the app's files." >&2
  exit 1
fi
MOUNT_PATH="${MOUNT%%|*}"
SUB_PATH="${MOUNT#*|}"
if [ -n "$SUB_PATH" ]; then
  FILE="$MOUNT_PATH"
else
  # A mounted directory holds the key, or the path an items entry gives it.
  ITEM="$(kubectl -n "$NS" get deploy "$DEPLOY" \
    -o "jsonpath={.spec.template.spec.volumes[?(@.name==\"$VOLUME\")].configMap.items[0].path}" 2>/dev/null || true)"
  FILE="${MOUNT_PATH%/}/${ITEM:-$KEY}"
fi

CONTAINER="$(kubectl -n "$NS" get deploy "$DEPLOY" -o 'jsonpath={.spec.template.spec.containers[0].name}' 2>/dev/null || true)"
PORT="$(kubectl -n "$NS" get deploy "$DEPLOY" -o 'jsonpath={.spec.template.spec.containers[0].ports[0].containerPort}' 2>/dev/null || true)"
PODS="$(kubectl -n "$NS" get pods -l "$selector" --field-selector=status.phase=Running \
  -o 'jsonpath={range .items[*]}{.metadata.name} {.metadata.deletionTimestamp}{"\n"}{end}' 2>/dev/null |
  awk 'NF == 1 { print $1 }' || true)"
if [ -z "$PODS" ]; then
  echo "FAIL: no pod of $NS/$DEPLOY is running to look inside." >&2
  exit 1
fi

WANT="$(kubectl -n "$NS" get cm "$CONFIG" -o "jsonpath={.data.${KEY//./\\.}}" 2>/dev/null || true)"
for pod in $PODS; do
  if ! pod_get_ok "$NS" "$pod" "${PORT:-8080}" "${APP_HEALTH_PATH:-/health}"; then
    echo "FAIL: $pod does not answer ${APP_HEALTH_PATH:-/health}." >&2
    exit 1
  fi
  if [ -n "$KNOWN" ] && ! kubectl -n "$NS" exec "$pod" -c "$CONTAINER" -- test -e "${DIR:-/app}/$KNOWN" >/dev/null 2>&1; then
    echo "FAIL: ${DIR:-/app}/$KNOWN is missing inside $pod: the mount hides what the image keeps in ${DIR:-/app}." >&2
    echo "  Mount only the settings file, or mount the ConfigMap at another path." >&2
    exit 1
  fi
  GOT="$(kubectl -n "$NS" exec "$pod" -c "$CONTAINER" -- cat "$FILE" 2>/dev/null || true)"
  if [ -z "$GOT" ] || { [ -n "$WANT" ] && [ "$GOT" != "$WANT" ]; }; then
    echo "FAIL: $FILE is missing or different inside $pod, so the settings in $CONFIG are not delivered." >&2
    echo "  Check where the volume is mounted: kubectl -n $NS get deploy $DEPLOY -o yaml" >&2
    exit 1
  fi
done

echo "OK: $NS/$DEPLOY runs $available/$desired replicas with $CONFIG delivered at $FILE and ${DIR:-/app} intact."
