#!/usr/bin/env bash
set -euo pipefail

NS="${TARGET_NAMESPACE:-go-api}"
DEPLOY="${TARGET_WORKLOAD:-go-api}"
FAULT="pvc-pending"
# The claim, its volume and its path, named as a team adding them would.
CLAIM="$DEPLOY-uploads"
VOLUME="uploads"
MOUNT_DIR="/var/lib/uploads"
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

claim_class() {
  kubectl -n "$NS" get pvc "$CLAIM" -o 'jsonpath={.spec.storageClassName}' 2>/dev/null || true
}

RECORDED_CLASS="$(fault_state_get "$FAULT" storage-class)"
if [ -n "$RECORDED_CLASS" ]; then
  if [ "$(claim_class)" = "$RECORDED_CLASS" ]; then
    echo "Fault already injected - nothing to do."
    exit 0
  fi
  # A run that was fixed or left half way starts again from the lab's own state.
  bash "$SCRIPT_DIR/resolve.sh" >/dev/null 2>&1 || true
elif [ -n "$(kubectl -n "$NS" get pvc "$CLAIM" -o name 2>/dev/null || true)" ]; then
  echo "ERROR: a claim named $CLAIM already exists in $NS, and this fault would replace it." >&2
  echo "  Inject into another app, or remove the claim if its data is not needed: kubectl -n $NS get pvc $CLAIM" >&2
  exit 1
fi

# The way out is a claim the cluster can fill, so it needs a class that works.
CLASSES="$(kubectl get storageclass -o name 2>/dev/null || true)"
if [ -z "$CLASSES" ]; then
  echo "ERROR: the cluster has no StorageClass, so no claim could be filled and there would be no fix." >&2
  echo "  Check with: kubectl get storageclass" >&2
  exit 1
fi
# The class named in the claim is one from another cluster, never one of these.
MISSING_CLASS=""
for class in gp3 premium-rwo managed-csi; do
  if ! printf '%s\n' "$CLASSES" | grep -qx -e "storageclass.storage.k8s.io/$class"; then
    MISSING_CLASS="$class"
    break
  fi
done
if [ -z "$MISSING_CLASS" ]; then
  echo "ERROR: the cluster already has every StorageClass this fault could name as missing." >&2
  echo "  Run it on a local lab: labctl start" >&2
  exit 1
fi

REPLICAS="$(kubectl -n "$NS" get deploy "$DEPLOY" -o 'jsonpath={.spec.replicas}' 2>/dev/null || true)"
# resolve.sh removes the volume by its name and path, and every claim that is not
# in this list, so nothing is changed unless both are known.
if ! CLAIMS="$(kubectl -n "$NS" get pvc -o 'jsonpath={.items[*].metadata.name}' 2>/dev/null)" ||
  ! VOLUMES="$(kubectl -n "$NS" get deploy "$DEPLOY" \
    -o 'jsonpath={range .spec.template.spec.volumes[*]}{.name}{"|"}{.persistentVolumeClaim.claimName}{"\n"}{end}' 2>/dev/null)" ||
  ! MOUNTS="$(kubectl -n "$NS" get deploy "$DEPLOY" \
    -o 'jsonpath={range .spec.template.spec.containers[0].volumeMounts[*]}{.name}{"|"}{.mountPath}{"\n"}{end}' 2>/dev/null)"; then
  echo "ERROR: could not list the claims and volumes $NS/$DEPLOY has now, so they could not be put back." >&2
  echo "  Is the cluster reachable? kubectl -n $NS get pvc" >&2
  exit 1
fi
if [ -n "$(printf '%s\n' "$VOLUMES" | awk -F'|' -v v="$VOLUME" '$1 == v')" ] ||
  [ -n "$(printf '%s\n' "$MOUNTS" | awk -F'|' -v d="$MOUNT_DIR" '{ sub(/\/$/, "", $2) } $2 == d')" ]; then
  echo "ERROR: $NS/$DEPLOY already has a volume named $VOLUME or mounted at $MOUNT_DIR, which this fault would replace." >&2
  echo "  Inject into another app: labctl app list" >&2
  exit 1
fi
SELECTOR="$(workload_selector "$NS" "$DEPLOY")"

# Arm the paging rule first so the on-call drill measures real detection.
# Tolerate a missing prometheus operator - the fault still works unpaged.
render_rule "$SCRIPT_DIR/alerts/rule.yaml" | kubectl apply -n "$MON_NS" -f - >/dev/null 2>&1 ||
  echo "Note: the alert rule could not be installed (a lab without monitoring has none), so this incident does not page. The brief is your alert."

# Record what resolve and the check need, before anything changes.
fault_state_save "$FAULT" "claim=$CLAIM" "volume=$VOLUME" "mount-dir=$MOUNT_DIR" \
  "storage-class=$MISSING_CLASS" "claims-before=${CLAIMS:-none}" "replicas=${REPLICAS:-1}"

echo "Rolling out the new release of $NS/$DEPLOY..."
render_targeted "$SCRIPT_DIR/manifests/claim.yaml" |
  sed -e "s|\${CLAIM}|$CLAIM|g" -e "s|\${STORAGE_CLASS_NAME}|$MISSING_CLASS|g" |
  kubectl -n "$NS" apply -f - >/dev/null
kubectl -n "$NS" patch deploy "$DEPLOY" --type=strategic -p \
  "{\"spec\":{\"template\":{\"spec\":{\"volumes\":[{\"name\":\"$VOLUME\",\"persistentVolumeClaim\":{\"claimName\":\"$CLAIM\"}}],\"containers\":[{\"name\":\"$CONTAINER\",\"volumeMounts\":[{\"name\":\"$VOLUME\",\"mountPath\":\"$MOUNT_DIR\"}]}]}}}}" >/dev/null

# Return once the new pod waits for a node, so the first status check sees it.
# FAULT_WAIT_SECONDS=0 skips the wait.
WAIT_SECONDS="${FAULT_WAIT_SECONDS:-60}"
waited=0
seen=""
while [ "$waited" -lt "$WAIT_SECONDS" ] && [ -z "$seen" ]; do
  seen="$(kubectl -n "$NS" get pods -l "${SELECTOR:-app.kubernetes.io/name=$DEPLOY}" \
    --field-selector=status.phase=Pending,spec.nodeName= -o name 2>/dev/null || true)"
  if [ -z "$seen" ]; then
    sleep 2
    waited=$((waited + 2))
  fi
done
if [ "$WAIT_SECONDS" -gt 0 ] && [ -z "$seen" ]; then
  echo "ERROR: no new pod of $NS/$DEPLOY was left waiting within ${WAIT_SECONDS}s, so the fault shows nothing." >&2
  echo "  Undoing the change..." >&2
  bash "$SCRIPT_DIR/resolve.sh" >/dev/null 2>&1 || true
  exit 1
fi
echo "Done. The rollout is in progress."
