#!/usr/bin/env bash
set -euo pipefail

NS="${TARGET_NAMESPACE:-go-api}"
DEPLOY="${TARGET_WORKLOAD:-go-api}"
FAULT="configmap-mount-shadows-dir"
# The settings ConfigMap and its volume, named as a team adding one would.
CONFIG="$DEPLOY-settings"
VOLUME="settings"
CONFIG_KEY="config.yaml"
# The directory the app's image keeps its binary in, and its working directory.
MOUNT_DIR="/app"
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
LIB="$(cd "$SCRIPT_DIR/../_lib" && pwd)"
MON_NS="${MONITORING_NAMESPACE:-monitoring}"
# shellcheck source=incidents/_lib/render.sh
. "$LIB/render.sh"
# shellcheck source=incidents/_lib/state.sh
. "$LIB/state.sh"
# shellcheck source=incidents/_lib/workload.sh
. "$LIB/workload.sh"

CONTAINER="$(kubectl -n "$NS" get deploy "$DEPLOY" -o 'jsonpath={.spec.template.spec.containers[0].name}' 2>/dev/null || true)"
if [ -z "$CONTAINER" ]; then
  echo "ERROR: deployment $NS/$DEPLOY not found." >&2
  echo "  Deploy the app first: labctl app deploy $DEPLOY" >&2
  exit 1
fi

# Guard on the fault itself, not on its record: a record can outlive a hand fix.
IN_USE="$(kubectl -n "$NS" get deploy "$DEPLOY" \
  -o "jsonpath={.spec.template.spec.volumes[?(@.configMap.name==\"$CONFIG\")].name}" 2>/dev/null || true)"
if [ -n "$IN_USE" ]; then
  echo "Fault already injected - nothing to do."
  exit 0
fi
# A ConfigMap of that name that the lab did not make is the team's own: leave it.
if [ -n "$(kubectl -n "$NS" get cm "$CONFIG" -o name 2>/dev/null || true)" ]; then
  echo "ERROR: a ConfigMap named $CONFIG already exists in $NS, and this fault would replace it." >&2
  echo "  Remove it or run: labctl incident resolve" >&2
  exit 1
fi

# Everything the fault needs to see is read before the lab changes: a running
# pod, and what its image keeps in the directory about to be covered.
SELECTOR="$(workload_selector "$NS" "$DEPLOY")"
POD="$(running_pod "$NS" "${SELECTOR:-app.kubernetes.io/name=$DEPLOY}")"
if [ -z "$POD" ]; then
  echo "ERROR: no pod of $NS/$DEPLOY is running to read $MOUNT_DIR from." >&2
  echo "  Wait for the rollout: kubectl -n $NS rollout status deploy/$DEPLOY" >&2
  exit 1
fi
LISTING="$(kubectl -n "$NS" exec "$POD" -c "$CONTAINER" -- ls -A "$MOUNT_DIR" 2>/dev/null || true)"
KNOWN="$(printf '%s\n' "$LISTING" | sed -n '1p')"
if [ -z "$KNOWN" ]; then
  echo "ERROR: $NS/$DEPLOY has nothing in $MOUNT_DIR for a mount to hide, or its image has no shell to list it." >&2
  echo "  This fault needs an image that keeps its files in $MOUNT_DIR, such as the lab's go-api or echo-server." >&2
  exit 1
fi
REPLICAS="$(kubectl -n "$NS" get deploy "$DEPLOY" -o 'jsonpath={.spec.replicas}' 2>/dev/null || true)"

# Arm the paging rule first so the on-call drill measures real detection.
# Tolerate a missing prometheus operator - the fault still works unpaged.
render_rule "$SCRIPT_DIR/alerts/rule.yaml" | kubectl apply -n "$MON_NS" -f - >/dev/null 2>&1 ||
  echo "Note: the alert rule could not be installed (a lab without monitoring has none), so this incident does not page. The brief is your alert."

# Record what resolve needs, before anything changes.
fault_state_save "$FAULT" "settings-configmap=$CONFIG" "settings-volume=$VOLUME" \
  "mount-dir=$MOUNT_DIR" "config-key=$CONFIG_KEY" "known-file=$KNOWN" "replicas=${REPLICAS:-1}"

echo "Rolling out the new settings for $NS/$DEPLOY..."
render_targeted "$SCRIPT_DIR/manifests/settings.yaml" | kubectl -n "$NS" apply -f - >/dev/null

kubectl -n "$NS" patch deploy "$DEPLOY" --type=strategic -p \
  "{\"spec\":{\"template\":{\"spec\":{\"volumes\":[{\"name\":\"$VOLUME\",\"configMap\":{\"name\":\"$CONFIG\"}}],\"containers\":[{\"name\":\"$CONTAINER\",\"volumeMounts\":[{\"name\":\"$VOLUME\",\"mountPath\":\"$MOUNT_DIR\",\"readOnly\":true}]}]}}}}" >/dev/null

# Return once the new pod has failed to start, so the first status check sees
# it. FAULT_WAIT_SECONDS=0 skips the wait.
WAIT_SECONDS="${FAULT_WAIT_SECONDS:-120}"
waited=0
seen=""
while [ "$waited" -lt "$WAIT_SECONDS" ] && [ -z "$seen" ]; do
  seen="$(kubectl -n "$NS" get pods -l "${SELECTOR:-app.kubernetes.io/name=$DEPLOY}" \
    -o 'jsonpath={range .items[*]}{.metadata.name}{" "}{.status.containerStatuses[*].state.waiting.reason}{"\n"}{end}' 2>/dev/null |
    awk '$2 ~ /^(CrashLoopBackOff|Error|StartError|RunContainerError|CreateContainerError)$/ { print $1; exit }' || true)"
  if [ -z "$seen" ]; then
    sleep 3
    waited=$((waited + 3))
  fi
done
if [ "$WAIT_SECONDS" -gt 0 ] && [ -z "$seen" ]; then
  echo "ERROR: the new pod of $NS/$DEPLOY did not fail to start within ${WAIT_SECONDS}s, so the fault shows nothing." >&2
  echo "  Undoing the change..." >&2
  bash "$SCRIPT_DIR/resolve.sh" >/dev/null 2>&1 || true
  exit 1
fi
echo "Done. The rollout is in progress."
