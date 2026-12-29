#!/usr/bin/env bash
set -euo pipefail

NS="${TARGET_NAMESPACE:-go-api}"
DEPLOY="${TARGET_WORKLOAD:-go-api}"
FAULT="volume-permission-denied"
# The claim, its volume, its path and the container that writes there, named as
# a team adding them would.
CLAIM="$DEPLOY-archive"
VOLUME="archive"
WRITER="archiver"
ARCHIVE_DIR="/var/lib/archive"
KEEP_FILE="archive-0001.log"
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
LIB="$(cd "$SCRIPT_DIR/../_lib" && pwd)"
MON_NS="${MONITORING_NAMESPACE:-monitoring}"
# Every wait shares this many seconds, which leaves room for the undo inside
# the engine's 5 minutes.
BUDGET=160
# shellcheck source=incidents/_lib/render.sh
. "$LIB/render.sh"
# shellcheck source=incidents/_lib/state.sh
. "$LIB/state.sh"
# shellcheck source=incidents/_lib/workload.sh
. "$LIB/workload.sh"

undo() {
  echo "Undoing the change..." >&2
  bash "$SCRIPT_DIR/resolve.sh" >/dev/null 2>&1 ||
    echo "  The undo did not finish. Run it again: labctl incident resolve <incident name>" >&2
  exit 1
}

# has <word> <list> - succeed when the word is in the space-separated list.
has() {
  case " $2 " in *" $1 "*) return 0 ;; esac
  return 1
}

render() {
  render_targeted "$SCRIPT_DIR/manifests/$1" |
    sed -e "s|\${CLAIM}|$CLAIM|g" -e "s|\${VOLUME}|$VOLUME|g" -e "s|\${WRITER}|$WRITER|g" \
      -e "s|\${ARCHIVE_DIR}|$ARCHIVE_DIR|g" -e "s|\${KEEP_FILE}|$KEEP_FILE|g"
}

if [ -z "$(kubectl -n "$NS" get deploy "$DEPLOY" -o 'jsonpath={.spec.template.spec.containers[0].name}' 2>/dev/null || true)" ]; then
  echo "ERROR: deployment $NS/$DEPLOY not found." >&2
  echo "  Deploy the app first: labctl app deploy $DEPLOY" >&2
  exit 1
fi

if [ -n "$(fault_state_get "$FAULT" claim)" ]; then
  INITS="$(fault_state_get "$FAULT" inits-before)"
  [ "$INITS" != none ] || INITS=""
  # "<fsGroup>|<the writer's user>|<its claim>|<init containers>" as the release
  # left them.
  if [ "$(kubectl -n "$NS" get deploy "$DEPLOY" -o "jsonpath={.spec.template.spec.securityContext.fsGroup}{\"|\"}{.spec.template.spec.containers[?(@.name==\"$WRITER\")].securityContext.runAsUser}{\"|\"}{.spec.template.spec.volumes[?(@.name==\"$VOLUME\")].persistentVolumeClaim.claimName}{\"|\"}{.spec.template.spec.initContainers[*].name}" 2>/dev/null || true)" \
    = "|10001|$CLAIM|$INITS" ]; then
    echo "Fault already injected - nothing to do."
    exit 0
  fi
  # A run that was fixed or left half way starts again from the lab's own state.
  # Without that, this run would record the wrong values as the originals.
  if ! bash "$SCRIPT_DIR/resolve.sh" >/dev/null 2>&1; then
    echo "ERROR: an earlier run of this incident could not be undone, so nothing was changed." >&2
    echo "  See that the cluster answers, then inject again: kubectl -n $NS get deploy $DEPLOY" >&2
    exit 1
  fi
fi

# What the app has before the release: resolve.sh removes every claim, volume
# and container that is not in these lists, so nothing changes unless all are
# known.
if ! CLAIMS="$(kubectl -n "$NS" get pvc -o 'jsonpath={.items[*].metadata.name}' 2>/dev/null)" ||
  ! VOLUMES="$(kubectl -n "$NS" get deploy "$DEPLOY" -o 'jsonpath={.spec.template.spec.volumes[*].name}' 2>/dev/null)" ||
  ! CONTAINERS="$(kubectl -n "$NS" get deploy "$DEPLOY" -o 'jsonpath={.spec.template.spec.containers[*].name}' 2>/dev/null)" ||
  ! INITS="$(kubectl -n "$NS" get deploy "$DEPLOY" -o 'jsonpath={.spec.template.spec.initContainers[*].name}' 2>/dev/null)" ||
  ! SECURITY="$(kubectl -n "$NS" get deploy "$DEPLOY" -o 'jsonpath={.spec.template.spec.securityContext}' 2>/dev/null)" ||
  ! STRATEGY="$(kubectl -n "$NS" get deploy "$DEPLOY" -o 'jsonpath={.spec.strategy}' 2>/dev/null)" ||
  ! REPLICAS="$(kubectl -n "$NS" get deploy "$DEPLOY" -o 'jsonpath={.spec.replicas}' 2>/dev/null)"; then
  echo "ERROR: could not read what $NS/$DEPLOY runs with now, so it could not be put back." >&2
  echo "  Is the cluster reachable? kubectl -n $NS get deploy $DEPLOY" >&2
  exit 1
fi
if has "$CLAIM" "$CLAIMS" || has "$VOLUME" "$VOLUMES" || has "$WRITER" "$CONTAINERS"; then
  echo "ERROR: $NS already has a claim named $CLAIM, or $DEPLOY a volume named $VOLUME or a container named $WRITER, which this fault would replace." >&2
  echo "  Inject into another app: labctl app list" >&2
  exit 1
fi
# The claim names no class, so it needs a default one.
if ! kubectl get storageclass -o 'jsonpath={range .items[*]}{.metadata.annotations.storageclass\.kubernetes\.io/is-default-class}{"\n"}{end}' 2>/dev/null | grep -qx true; then
  echo "ERROR: the cluster has no default StorageClass, so the release's claim would get no volume." >&2
  echo "  Check with: kubectl get storageclass" >&2
  exit 1
fi

# Arm the paging rule first so the on-call drill measures real detection.
# Tolerate a missing prometheus operator: the fault still works unpaged.
render_rule "$SCRIPT_DIR/alerts/rule.yaml" | kubectl apply -n "$MON_NS" -f - >/dev/null 2>&1 ||
  echo "Note: the alert rule could not be installed (a lab without monitoring has none), so this incident does not page. The brief is your alert."

# Record what resolve and the check need, before anything changes.
fault_state_save "$FAULT" "claim=$CLAIM" "writer=$WRITER" "mount-dir=$ARCHIVE_DIR" "keep-file=$KEEP_FILE" \
  "claims-before=${CLAIMS:-none}" "volumes-before=${VOLUMES:-none}" \
  "containers-before=${CONTAINERS:-none}" "inits-before=${INITS:-none}" \
  "original-security=${SECURITY:-none}" "original-strategy=${STRATEGY:-none}" "replicas=${REPLICAS:-1}"

echo "Restoring the archive and rolling out the new release of $NS/$DEPLOY..."
kubectl -n "$NS" delete pod "$CLAIM-restore" --ignore-not-found >/dev/null 2>&1 || true
render claim.yaml | kubectl -n "$NS" apply -f - >/dev/null || undo
render restore.yaml | kubectl -n "$NS" apply -f - >/dev/null || undo
if ! kubectl -n "$NS" wait --for='jsonpath={.status.phase}=Succeeded' "pod/$CLAIM-restore" \
  --timeout="$(time_left "$BUDGET" 90)s" >/dev/null 2>&1; then
  echo "ERROR: the archive could not be restored to the claim $CLAIM, so there is no release to roll out." >&2
  echo "  It needs a volume and the image busybox:1.36: kubectl get storageclass; kubectl -n $NS get events" >&2
  undo
fi
kubectl -n "$NS" delete pod "$CLAIM-restore" --ignore-not-found >/dev/null 2>&1 || true
kubectl -n "$NS" patch deploy "$DEPLOY" --type=strategic -p "$(render release.yaml)" >/dev/null || undo

# Return once a write has failed, so the first look at the pods shows it.
# FAULT_WAIT_SECONDS=0 skips the wait.
WAIT_SECONDS="$(time_left "$BUDGET" "${FAULT_WAIT_SECONDS:-90}")"
WAIT_END=$((SECONDS + WAIT_SECONDS))
seen=""
while [ "$SECONDS" -lt "$WAIT_END" ] && [ -z "$seen" ]; do
  seen="$(kubectl -n "$NS" logs "deploy/$DEPLOY" -c "$WRITER" --tail=5 2>/dev/null | grep 'Permission denied' || true)"
  [ -n "$seen" ] || sleep 2
done
if [ "$WAIT_SECONDS" -gt 0 ] && [ -z "$seen" ]; then
  echo "ERROR: the new release of $NS/$DEPLOY did not show the symptom within ${WAIT_SECONDS}s." >&2
  echo "  See what its pods do: kubectl -n $NS get pods" >&2
  undo
fi
echo "Done. The release is out."
