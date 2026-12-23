#!/usr/bin/env bash
set -euo pipefail

NS="${TARGET_NAMESPACE:-go-api}"
DEPLOY="${TARGET_WORKLOAD:-go-api}"
FAULT="node-taint-not-tolerated"
# The reservation, written the way the Kubernetes docs dedicate a node: the same
# key and value as a label and as a taint.
KEY="dedicated"
EFFECT="NoSchedule"
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
LIB="$(cd "$SCRIPT_DIR/../_lib" && pwd)"
MON_NS="${MONITORING_NAMESPACE:-monitoring}"
# shellcheck source=incidents/_lib/state.sh
. "$LIB/state.sh"
# shellcheck source=incidents/_lib/render.sh
. "$LIB/render.sh"
# shellcheck source=incidents/_lib/workload.sh
. "$LIB/workload.sh"

pod_spec() {
  kubectl -n "$NS" get deploy "$DEPLOY" -o "jsonpath={.spec.template.spec$1}" 2>/dev/null || true
}

RECORDED_NODE="$(fault_state_get "$FAULT" node)"
if [ -n "$RECORDED_NODE" ]; then
  if [ "$(pod_spec ".tolerations[?(@.key==\"$KEY\")].effect")" = NoExecute ]; then
    echo "Fault already injected - nothing to do."
    exit 0
  fi
  # A run that was fixed or left half way starts again from the lab's own state.
  bash "$SCRIPT_DIR/resolve.sh" >/dev/null 2>&1 || true
fi

if [ -z "$(pod_spec '.containers[0].name')" ]; then
  echo "ERROR: deployment $NS/$DEPLOY not found." >&2
  echo "  Deploy the app first: labctl app deploy $DEPLOY" >&2
  exit 1
fi

# One "<name>|<Ready>|<unschedulable>|<control plane>|<taint keys>" line a node.
# Only a node that takes ordinary pods can be reserved. The pods already on it
# stay, so a lab with a single such node works too.
NODES="$(kubectl get nodes -o 'jsonpath={range .items[*]}{.metadata.name}{"|"}{.status.conditions[?(@.type=="Ready")].status}{"|"}{.spec.unschedulable}{"|"}{.metadata.labels.node-role\.kubernetes\.io/control-plane}{"|"}{.spec.taints[*].key}{"\n"}{end}' 2>/dev/null |
  awk -F'|' '$2 == "True" && $3 != "true" && $5 == ""' || true)"
# A worker first, and the control plane only when nothing else takes pods.
NODE="$(printf '%s\n' "$NODES" | awk -F'|' '$4 == "" && $1 != "" { print $1; exit }')"
[ -n "$NODE" ] || NODE="$(printf '%s\n' "$NODES" | awk -F'|' '$1 != "" { print $1; exit }')"
if [ -z "$NODE" ]; then
  echo "ERROR: no node can be reserved: each one is not Ready, cordoned or tainted already." >&2
  echo "  See them: kubectl describe nodes | grep -E '^(Name|Taints|Unschedulable)'" >&2
  exit 1
fi
if [ -n "$(kubectl get node "$NODE" -o "jsonpath={.metadata.labels.$KEY}" 2>/dev/null || true)" ]; then
  echo "ERROR: node $NODE already has a label named $KEY, which this fault would replace." >&2
  echo "  See it: kubectl get node $NODE --show-labels" >&2
  exit 1
fi

ORIG_SELECTOR="$(pod_spec .nodeSelector)"
ORIG_TOLERATIONS="$(pod_spec .tolerations)"
ORIG_AFFINITY="$(pod_spec .affinity)"
ORIG_NODE_NAME="$(pod_spec .nodeName)"
REPLICAS="$(kubectl -n "$NS" get deploy "$DEPLOY" -o 'jsonpath={.spec.replicas}' 2>/dev/null || true)"
SELECTOR="$(workload_selector "$NS" "$DEPLOY")"

# Arm the paging rule first so the on-call drill measures real detection.
# Tolerate a missing prometheus operator: the fault still works unpaged.
render_rule "$SCRIPT_DIR/alerts/rule.yaml" | kubectl apply -n "$MON_NS" -f - >/dev/null 2>&1 ||
  echo "Note: the alert rule could not be installed (a lab without monitoring has none), so this incident does not page. The brief is your alert."

fault_state_save "$FAULT" "node=$NODE" "key=$KEY" "value=$DEPLOY" "effect=$EFFECT" \
  "original-selector=${ORIG_SELECTOR:-none}" "original-tolerations=${ORIG_TOLERATIONS:-none}" \
  "original-affinity=${ORIG_AFFINITY:-none}" "original-nodename=${ORIG_NODE_NAME:-none}" \
  "replicas=${REPLICAS:-1}"

echo "Reserving a node for $NS/$DEPLOY and rolling out its new release..."
kubectl patch node "$NODE" --type=merge -p "{\"metadata\":{\"labels\":{\"$KEY\":\"$DEPLOY\"}}}" >/dev/null
kubectl taint node "$NODE" "$KEY=$DEPLOY:$EFFECT" --overwrite >/dev/null

# The toleration has the taint's key and value and another effect. It joins the
# app's own tolerations, and the selector sends the pod to the reserved node.
TOLERATION="{\"key\":\"$KEY\",\"operator\":\"Equal\",\"value\":\"$DEPLOY\",\"effect\":\"NoExecute\"}"
if [ -n "$ORIG_TOLERATIONS" ]; then
  ADD_TOLERATION="{\"op\":\"add\",\"path\":\"/spec/template/spec/tolerations/-\",\"value\":$TOLERATION}"
else
  ADD_TOLERATION="{\"op\":\"add\",\"path\":\"/spec/template/spec/tolerations\",\"value\":[$TOLERATION]}"
fi
if [ -n "$ORIG_SELECTOR" ]; then
  ADD_SELECTOR="{\"op\":\"add\",\"path\":\"/spec/template/spec/nodeSelector/$KEY\",\"value\":\"$DEPLOY\"}"
else
  ADD_SELECTOR="{\"op\":\"add\",\"path\":\"/spec/template/spec/nodeSelector\",\"value\":{\"$KEY\":\"$DEPLOY\"}}"
fi
kubectl -n "$NS" patch deploy "$DEPLOY" --type=json -p "[$ADD_SELECTOR,$ADD_TOLERATION]" >/dev/null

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
  echo "Undoing the change..." >&2
  bash "$SCRIPT_DIR/resolve.sh" >/dev/null 2>&1 || true
  exit 1
fi
echo "Done. The rollout is in progress."
