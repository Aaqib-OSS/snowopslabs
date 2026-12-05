#!/usr/bin/env bash
set -euo pipefail

NS="${TARGET_NAMESPACE:-go-api}"
DEPLOY="${TARGET_WORKLOAD:-go-api}"
FAULT="webhook-cert-expired"
MARK="labfault-$FAULT"
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
LIB="$(cd "$SCRIPT_DIR/../_lib" && pwd)"
# shellcheck source=incidents/_lib/state.sh
. "$LIB/state.sh"

WEBHOOK="$(fault_state_get "$FAULT" webhook)"
WEBHOOK_NS="$(fault_state_get "$FAULT" namespace)"

# The webhook and its backend go, fixed or not: they are the fault's objects,
# and a webhook with failurePolicy Fail left behind refuses pods the moment its
# backend is gone. The configuration goes first, so no pod is refused while
# the backend shuts down. Ones with no record are someone else's and stay.
if [ -n "$WEBHOOK" ]; then
  echo "Removing the pod policy webhook..."
  kubectl delete validatingwebhookconfiguration "$WEBHOOK" --ignore-not-found >/dev/null
elif [ -n "$(kubectl get validatingwebhookconfiguration pod-policy -o name 2>/dev/null || true)" ]; then
  echo "No record that this fault created the pod-policy webhook - leaving it in place."
  echo "  If it is what refuses pods in $NS, renew its certificate or remove it:"
  echo "    kubectl get validatingwebhookconfiguration pod-policy -o yaml"
fi
if [ -n "$WEBHOOK_NS" ]; then
  kubectl delete namespace "$WEBHOOK_NS" --ignore-not-found --wait=false >/dev/null
fi

fault_state_clear "$FAULT"
# Drop the labfault-* annotations an earlier drill may have left behind.
# shellcheck source=incidents/_lib/marks.sh
. "$(cd "$(dirname "$0")/../_lib" && pwd)/marks.sh"
clear_marks "$NS" "$DEPLOY"

MON_NS="${MONITORING_NAMESPACE:-monitoring}"
kubectl delete prometheusrule "$MARK" labfault-silent -n "$MON_NS" --ignore-not-found 2>/dev/null || true

# The ReplicaSet the fault stalled retries on its own, with a backoff that has
# grown while the webhook refused it.
echo "Waiting for the rollout to complete..."
kubectl -n "$NS" rollout status "deploy/$DEPLOY" --timeout=120s || true
echo "Resolved."
