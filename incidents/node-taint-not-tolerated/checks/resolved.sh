#!/usr/bin/env bash
# Passes (exit 0) when the fault is resolved: the release has rolled out, every
# pod runs on the reserved node because the scheduler put it there, and the node
# is still reserved.
#
# Any toleration that matches the taint passes, as does node affinity in place
# of the selector. Removing the taint opens the node to everything, dropping the
# selector leaves the app on a shared node, a toleration for every taint lets the
# app onto nodes that are failing, and nodeName skips the scheduler: those fail.
set -euo pipefail
NS="${TARGET_NAMESPACE:-go-api}"
DEPLOY="${TARGET_WORKLOAD:-go-api}"
FAULT="node-taint-not-tolerated"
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
  echo "  Its events say why each node was ruled out. Stuck? '${LAB_HINT_COMMAND:-labctl incident hint}' walks you in.${LAB_HINT_COST:+ Each hint costs ${LAB_HINT_COST}% of the score.}" >&2
  exit 1
fi
assert_workload_healthy "$NS" "$DEPLOY"

# With no record no node was reserved: a healthy rollout is the answer.
if [ "$recorded" -ne 0 ]; then
  echo "OK: $NS/$DEPLOY has rolled out, $DESIRED_REPLICAS/$DESIRED_REPLICAS replicas ready."
  exit 0
fi
NODE="$(fault_state_get "$FAULT" node)"
KEY="$(fault_state_get "$FAULT" key)"
VALUE="$(fault_state_get "$FAULT" value)"
EFFECT="$(fault_state_get "$FAULT" effect)"

TAINTS="$(kubectl get node "$NODE" -o 'jsonpath={range .spec.taints[*]}{.key}={.value}:{.effect}{"\n"}{end}' 2>/dev/null || true)"
if ! printf '%s\n' "$TAINTS" | grep -qxF -e "$KEY=$VALUE:$EFFECT"; then
  echo "FAIL: node $NODE is no longer reserved for $VALUE, so any pod can take its room." >&2
  echo "  Reserve it again: kubectl taint node $NODE $KEY=$VALUE:$EFFECT --overwrite" >&2
  exit 1
fi

if ! PLACED="$(kubectl -n "$NS" get pods -l "$SELECTOR" --field-selector=status.phase=Running \
  -o 'jsonpath={range .items[*]}{.metadata.name}{"|"}{.spec.nodeName}{"|"}{.metadata.deletionTimestamp}{"\n"}{end}' 2>/dev/null |
  awk -F'|' 'NF == 3 && $3 == "" { print $1 "|" $2 }')" || [ -z "$PLACED" ]; then
  echo "FAIL: no pod of $NS/$DEPLOY is running." >&2
  exit 1
fi
ELSEWHERE="$(printf '%s\n' "$PLACED" | awk -F'|' -v n="$NODE" '$2 != n { print $1 " on " $2; exit }')"
if [ -n "$ELSEWHERE" ]; then
  echo "FAIL: $ELSEWHERE is not on $NODE, the node reserved for $VALUE." >&2
  echo "  The release is to run there, away from other workloads." >&2
  exit 1
fi

pod_spec() {
  kubectl -n "$NS" get deploy "$DEPLOY" -o "jsonpath={$1}" 2>/dev/null || true
}
if [ -n "$(pod_spec .spec.template.spec.nodeName)" ]; then
  echo "FAIL: $NS/$DEPLOY names its node in nodeName, which skips the scheduler and its checks." >&2
  echo "  Select the node by its label and let the scheduler place the pod." >&2
  exit 1
fi
PINNED="$(pod_spec ".spec.template.spec.nodeSelector.$KEY")$(pod_spec '.spec.template.spec.affinity.nodeAffinity.requiredDuringSchedulingIgnoredDuringExecution.nodeSelectorTerms[*].matchExpressions[*].key')"
PINNED="$PINNED$(pod_spec '.spec.template.spec.nodeSelector.kubernetes\.io/hostname')"
if [ -z "$PINNED" ]; then
  echo "FAIL: $NS/$DEPLOY is on $NODE now, but nothing in its pod template sends it there." >&2
  echo "  The next pod could land on a shared node. Select the node by its label again." >&2
  exit 1
fi
# A toleration with no key and the operator Exists matches every taint, the ones
# Kubernetes puts on a failing node included.
BLANKET="$(kubectl -n "$NS" get deploy "$DEPLOY" \
  -o 'jsonpath={range .spec.template.spec.tolerations[*]}{.key}{"|"}{.operator}{"\n"}{end}' 2>/dev/null |
  awk -F'|' '$1 == "" && $2 == "Exists"' || true)"
if [ -n "$BLANKET" ]; then
  echo "FAIL: $NS/$DEPLOY tolerates every taint, so it is also kept on nodes that are failing or being drained." >&2
  echo "  Tolerate the taint of the reserved node only." >&2
  exit 1
fi

echo "OK: $NS/$DEPLOY runs on $NODE, which is still reserved for it."
