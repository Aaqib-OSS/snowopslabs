#!/usr/bin/env bash
set -euo pipefail

NS="${TARGET_NAMESPACE:-go-api}"
DEPLOY="${TARGET_WORKLOAD:-go-api}"
FAULT="node-taint-not-tolerated"
MARK="labfault-$FAULT"
MON_NS="${MONITORING_NAMESPACE:-monitoring}"
LIB="$(cd "$(dirname "$0")/../_lib" && pwd)"
# shellcheck source=incidents/_lib/state.sh
. "$LIB/state.sh"
# shellcheck source=incidents/_lib/workload.sh
. "$LIB/workload.sh"

NODE="$(fault_state_get "$FAULT" node)"
KEY="$(fault_state_get "$FAULT" key)"

OPS=""
# restore <field> <recorded value> <json|text> - put one pod spec field back to
# its recorded value, whatever a hand fix made of it, when it differs.
restore() {
  now="$(kubectl -n "$NS" get deploy "$DEPLOY" -o "jsonpath={.spec.template.spec.$1}" 2>/dev/null || true)"
  want="$2"
  [ "$want" != none ] || want=""
  [ "$now" != "$want" ] || return 0
  path="/spec/template/spec/$1"
  if [ -z "$want" ]; then
    op="{\"op\":\"remove\",\"path\":\"$path\"}"
  elif [ "$3" = text ]; then
    op="{\"op\":\"add\",\"path\":\"$path\",\"value\":\"$want\"}"
  else
    op="{\"op\":\"add\",\"path\":\"$path\",\"value\":$want}"
  fi
  OPS="${OPS:+$OPS,}$op"
}

if [ -z "$NODE" ] || [ -z "$KEY" ]; then
  echo "No record of the reserved node, so nodes and $NS/$DEPLOY are left as they are."
  echo "  To go back to the release before: kubectl -n $NS rollout undo deploy/$DEPLOY"
  echo "  To see which nodes are reserved: kubectl describe nodes | grep -A2 Taints"
else
  restore nodeSelector "$(fault_state_get "$FAULT" original-selector)" json
  restore tolerations "$(fault_state_get "$FAULT" original-tolerations)" json
  restore affinity "$(fault_state_get "$FAULT" original-affinity)" json
  restore nodeName "$(fault_state_get "$FAULT" original-nodename)" text
  if [ -n "$OPS" ]; then
    echo "Restoring where $NS/$DEPLOY may run..."
    kubectl -n "$NS" patch deploy "$DEPLOY" --type=json -p "[$OPS]" >/dev/null || true
  else
    echo "$NS/$DEPLOY is already back to its own placement."
  fi
  restore_replicas "$NS" "$DEPLOY" "$(fault_state_get "$FAULT" replicas)"
  # Both are errors when a hand fix removed them first, which is fine.
  kubectl taint node "$NODE" "$KEY-" >/dev/null 2>&1 || true
  kubectl patch node "$NODE" --type=merge -p "{\"metadata\":{\"labels\":{\"$KEY\":null}}}" >/dev/null 2>&1 || true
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
