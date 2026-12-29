#!/usr/bin/env bash
# Passes (exit 0) when the fault is resolved: the release has rolled out, and
# its archiver, still running as a user that is not root, can write to the
# claim that holds the restored archive.
#
# It writes a file through the running container, so a pod-level fsGroup and an
# init container that sets the owner both pass. Running the archiver as root or
# privileged, a volume that goes away with the pod, a new empty claim, or a
# release without the archiver make the pod Ready and fail.
set -euo pipefail
NS="${TARGET_NAMESPACE:-go-api}"
DEPLOY="${TARGET_WORKLOAD:-go-api}"
FAULT="volume-permission-denied"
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
assert_replicas_kept "$NS" "$DEPLOY" "$(fault_state_get "$FAULT" replicas)"

# With no record there is no release to compare with: a healthy rollout is the answer.
if [ "$recorded" -ne 0 ]; then
  assert_workload_healthy "$NS" "$DEPLOY"
  echo "OK: $NS/$DEPLOY has rolled out, $DESIRED_REPLICAS/$DESIRED_REPLICAS replicas ready."
  exit 0
fi

WRITER="$(fault_state_get "$FAULT" writer)"
DIR="$(fault_state_get "$FAULT" mount-dir)"
KEEP="$(fault_state_get "$FAULT" keep-file)"
if [ -z "$WRITER" ] || [ -z "$DIR" ] || [ -z "$KEEP" ]; then
  echo "FAIL: could not read the state of the lab. Is the cluster reachable? kubectl get nodes" >&2
  exit 1
fi

# "<name>|<privileged>" when the release's container is there.
if ! CONTAINER="$(kubectl -n "$NS" get deploy "$DEPLOY" \
  -o "jsonpath={range .spec.template.spec.containers[?(@.name==\"$WRITER\")]}{.name}{\"|\"}{.securityContext.privileged}{end}" 2>/dev/null)"; then
  echo "FAIL: could not read deployment $NS/$DEPLOY. Is the cluster reachable?" >&2
  exit 1
fi
if [ -z "$CONTAINER" ]; then
  echo "FAIL: $NS/$DEPLOY runs without the container $WRITER, so nothing keeps the archive." >&2
  echo "  The release needs it. Roll it out again and make it work." >&2
  exit 1
fi
if [ "${CONTAINER#*|}" = true ]; then
  echo "FAIL: the container $WRITER is privileged, which gives it the node's own access." >&2
  echo "  It needs to write to one directory. Give it that and nothing more." >&2
  exit 1
fi

assert_workload_healthy "$NS" "$DEPLOY"

VOLUME="$(kubectl -n "$NS" get deploy "$DEPLOY" \
  -o "jsonpath={range .spec.template.spec.containers[?(@.name==\"$WRITER\")].volumeMounts[*]}{.name}{\"|\"}{.mountPath}{\"\\n\"}{end}" 2>/dev/null |
  awk -F'|' -v d="$DIR" '{ sub(/\/$/, "", $2) } $2 == d { print $1; exit }' || true)"
if [ -z "$VOLUME" ]; then
  echo "FAIL: nothing is mounted at $DIR in the container $WRITER, where the release keeps the archive." >&2
  exit 1
fi
CLAIM="$(kubectl -n "$NS" get deploy "$DEPLOY" \
  -o "jsonpath={.spec.template.spec.volumes[?(@.name==\"$VOLUME\")].persistentVolumeClaim.claimName}" 2>/dev/null || true)"
if [ -z "$CLAIM" ]; then
  echo "FAIL: the volume at $DIR is not a PersistentVolumeClaim, so the archive is lost when the pod is replaced." >&2
  echo "  The release needs storage that outlives its pods." >&2
  exit 1
fi

SELECTOR="$(workload_selector "$NS" "$DEPLOY")"
POD="$(running_pod "$NS" "${SELECTOR:-app.kubernetes.io/name=$DEPLOY}")"
if [ -z "$POD" ]; then
  echo "FAIL: no pod of $NS/$DEPLOY is running to look inside." >&2
  exit 1
fi
# Ask the container who it is and have it write a file of its own.
# shellcheck disable=SC2016 # expanded by the container's shell
SEEN="$(kubectl -n "$NS" exec "$POD" -c "$WRITER" -- sh -c \
  'echo "uid=$(id -u)"; [ ! -e "$1/$2" ] || echo kept; if (: >"$1/.write-check") 2>/dev/null; then rm -f "$1/.write-check"; echo written; fi' \
  sh "$DIR" "$KEEP" 2>/dev/null || true)"
case "$SEEN" in
  *uid=*) ;;
  *)
    echo "FAIL: could not run a command in the container $WRITER of $POD, so nothing shows that it can write to $DIR." >&2
    echo "  See what the pod does: kubectl -n $NS describe pod $POD" >&2
    exit 1
    ;;
esac
if printf '%s\n' "$SEEN" | grep -qx 'uid=0'; then
  echo "FAIL: the container $WRITER now runs as root, which can write anywhere it can reach." >&2
  echo "  The release runs it as a user of its own. Keep that user, and let it write to $DIR." >&2
  exit 1
fi
if ! printf '%s\n' "$SEEN" | grep -qx written; then
  echo "FAIL: the container $WRITER of $POD cannot write to $DIR." >&2
  echo "  Stuck? '${LAB_HINT_COMMAND:-labctl incident hint}' walks you in.${LAB_HINT_COST:+ Each hint costs ${LAB_HINT_COST}% of the score.}" >&2
  exit 1
fi
if ! printf '%s\n' "$SEEN" | grep -qx kept; then
  echo "FAIL: $DIR/$KEEP is gone: the claim $CLAIM does not hold the archive that was restored." >&2
  echo "  Mount the claim that has it. If that one was deleted, start again: labctl incident resolve, then inject." >&2
  exit 1
fi

echo "OK: $NS/$DEPLOY has rolled out, and $WRITER writes to the claim $CLAIM at $DIR without being root."
