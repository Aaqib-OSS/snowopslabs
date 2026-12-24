#!/usr/bin/env bash
set -euo pipefail

NS="${TARGET_NAMESPACE:-go-api}"
DEPLOY="${TARGET_WORKLOAD:-go-api}"
FAULT="pvc-pending"
MARK="labfault-$FAULT"
MON_NS="${MONITORING_NAMESPACE:-monitoring}"
LIB="$(cd "$(dirname "$0")/../_lib" && pwd)"
# shellcheck source=incidents/_lib/state.sh
. "$LIB/state.sh"
# shellcheck source=incidents/_lib/workload.sh
. "$LIB/workload.sh"

CLAIM="$(fault_state_get "$FAULT" claim)"
VOLUME="$(fault_state_get "$FAULT" volume)"
MOUNT_DIR="$(fault_state_get "$FAULT" mount-dir)"
CLASS="$(fault_state_get "$FAULT" storage-class)"
CLAIMS_BEFORE="$(fault_state_get "$FAULT" claims-before)"
PODSPEC='.spec.template.spec'

if [ -z "$CLAIM" ]; then
  echo "No record of the release's claim, so the volumes of $NS/$DEPLOY are left as they are."
  echo "  To go back to the release before: kubectl -n $NS rollout undo deploy/$DEPLOY"
else
  # The release's volume, whatever a hand fix turned it into: the one mounted at
  # the release's path, the one with its name, and any that uses the claim.
  VOLUMES="$(kubectl -n "$NS" get deploy "$DEPLOY" \
    -o "jsonpath={range $PODSPEC.volumes[*]}{.name}{\"|\"}{.persistentVolumeClaim.claimName}{\"\\n\"}{end}" 2>/dev/null || true)"
  MOUNTS="$(kubectl -n "$NS" get deploy "$DEPLOY" \
    -o "jsonpath={range $PODSPEC.containers[0].volumeMounts[*]}{.name}{\"|\"}{.mountPath}{\"\\n\"}{end}" 2>/dev/null || true)"
  AT_PATH="$(printf '%s\n' "$MOUNTS" | awk -F'|' -v d="$MOUNT_DIR" '{ sub(/\/$/, "", $2) } $2 == d { print $1; exit }')"
  GONE="$(printf '%s\n' "$VOLUMES" | awk -F'|' -v c="$CLAIM" -v v="$VOLUME" -v p="$AT_PATH" \
    '$1 != "" && ($2 == c || $1 == v || $1 == p) { printf "%s ", $1 }')"
  CLAIMS="$CLAIM $(printf '%s\n' "$VOLUMES" | awk -F'|' -v g="$GONE" \
    'BEGIN { n = split(g, a, " ") } $2 != "" { for (i = 1; i <= n; i++) if ($1 == a[i]) printf "%s ", $2 }')"

  OPS=""
  add_op() {
    OPS="${OPS:+$OPS,}{\"op\":\"remove\",\"path\":\"$1\"}"
  }
  # indexes_of <lines> - the zero-based positions of the volumes in GONE,
  # highest first, so a removal does not shift the ones still to come.
  indexes_of() {
    printf '%s\n' "$1" | awk -F'|' -v g="$GONE" \
      'BEGIN { n = split(g, a, " ") } { for (i = 1; i <= n; i++) if ($1 == a[i]) print NR - 1 }' | sort -rn
  }
  for i in $(indexes_of "$MOUNTS"); do add_op "/spec/template/spec/containers/0/volumeMounts/$i"; done
  for i in $(indexes_of "$VOLUMES"); do add_op "/spec/template/spec/volumes/$i"; done
  if [ -n "$OPS" ]; then
    echo "Taking the uploads volume off $NS/$DEPLOY..."
    kubectl -n "$NS" patch deploy "$DEPLOY" --type=json -p "[$OPS]" >/dev/null || true
  else
    echo "The uploads volume is already gone."
  fi

  restore_replicas "$NS" "$DEPLOY" "$(fault_state_get "$FAULT" replicas)"
  # A claim the app had before the release is not the fault's to delete, and with
  # no list of those only the release's own claim goes.
  [ -n "$CLAIMS_BEFORE" ] || CLAIMS="$CLAIM"
  # In the background: a claim waits for the last pod that uses it.
  for claim in $CLAIMS; do
    case " $CLAIMS_BEFORE " in
      *" $claim "*) ;;
      *) kubectl -n "$NS" delete pvc "$claim" --ignore-not-found --wait=false >/dev/null 2>&1 || true ;;
    esac
  done
  # inject.sh picks a class the cluster does not have, so one of that name was
  # made as the fix.
  [ -z "$CLASS" ] || kubectl delete storageclass "$CLASS" --ignore-not-found >/dev/null 2>&1 || true
fi

# shellcheck source=incidents/_lib/marks.sh
. "$LIB/marks.sh"
clear_marks "$NS" "$DEPLOY"
kubectl delete prometheusrule "$MARK" labfault-silent -n "$MON_NS" --ignore-not-found 2>/dev/null || true

echo "Waiting for the rollout to complete..."
kubectl -n "$NS" rollout status "deploy/$DEPLOY" --timeout=120s || true
if [ -n "$CLAIM" ]; then
  kubectl -n "$NS" wait --for=delete "pvc/$CLAIM" --timeout=60s >/dev/null 2>&1 || true
fi
fault_state_clear "$FAULT"
echo "Resolved."
