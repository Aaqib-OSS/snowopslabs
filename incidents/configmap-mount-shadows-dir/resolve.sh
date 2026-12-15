#!/usr/bin/env bash
set -euo pipefail

NS="${TARGET_NAMESPACE:-go-api}"
DEPLOY="${TARGET_WORKLOAD:-go-api}"
FAULT="configmap-mount-shadows-dir"
MARK="labfault-$FAULT"
MON_NS="${MONITORING_NAMESPACE:-monitoring}"
LIB="$(cd "$(dirname "$0")/../_lib" && pwd)"
# shellcheck source=incidents/_lib/state.sh
. "$LIB/state.sh"

CONFIG="$(fault_state_get "$FAULT" settings-configmap)"
CONFIG="${CONFIG:-$DEPLOY-settings}"
PODSPEC='.spec.template.spec'

# Every volume that reads the ConfigMap goes, and every mount of one, whatever
# a hand fix did to it, so the Deployment is back as it was before the change.
VOLUMES="$(kubectl -n "$NS" get deploy "$DEPLOY" \
  -o "jsonpath={range $PODSPEC.volumes[*]}{.name}{\"|\"}{.configMap.name}{\"\\n\"}{end}" 2>/dev/null || true)"
GONE="$(printf '%s\n' "$VOLUMES" | awk -F'|' -v cm="$CONFIG" '$2 == cm { printf "%s ", $1 }')"

OPS=""
add_op() {
  OPS="${OPS:+$OPS,}{\"op\":\"remove\",\"path\":\"$1\"}"
}
if [ -n "$GONE" ]; then
  NAMES="$(kubectl -n "$NS" get deploy "$DEPLOY" -o "jsonpath={range $PODSPEC.containers[*]}{.name}{\"\\n\"}{end}" 2>/dev/null || true)"
  c=0
  for _ in $NAMES; do
    MOUNTS="$(kubectl -n "$NS" get deploy "$DEPLOY" \
      -o "jsonpath={range $PODSPEC.containers[$c].volumeMounts[*]}{.name}{\"\\n\"}{end}" 2>/dev/null || true)"
    # Highest index first, so a removal does not shift the ones still to come.
    for i in $(printf '%s\n' "$MOUNTS" | awk -v gone="$GONE" 'BEGIN { n = split(gone, g, " ") } { for (k = 1; k <= n; k++) if ($1 == g[k]) print NR - 1 }' | sort -rn); do
      add_op "/spec/template/spec/containers/$c/volumeMounts/$i"
    done
    c=$((c + 1))
  done
  for i in $(printf '%s\n' "$VOLUMES" | awk -F'|' -v cm="$CONFIG" '$2 == cm { print NR - 1 }' | sort -rn); do
    add_op "/spec/template/spec/volumes/$i"
  done
fi
if [ -n "$OPS" ]; then
  echo "Removing the $CONFIG volume from $NS/$DEPLOY..."
  kubectl -n "$NS" patch deploy "$DEPLOY" --type=json -p "[$OPS]" >/dev/null || true
else
  echo "The $CONFIG volume is already gone."
fi

# The ConfigMap is the fault's own, so it goes whatever state the Deployment
# was left in.
kubectl -n "$NS" delete configmap "$CONFIG" --ignore-not-found >/dev/null 2>&1 || true

fault_state_clear "$FAULT"
# shellcheck source=incidents/_lib/marks.sh
. "$LIB/marks.sh"
clear_marks "$NS" "$DEPLOY"
kubectl delete prometheusrule "$MARK" labfault-silent -n "$MON_NS" --ignore-not-found 2>/dev/null || true

echo "Waiting for the rollout to complete..."
kubectl -n "$NS" rollout status "deploy/$DEPLOY" --timeout=120s || true
echo "Resolved."
