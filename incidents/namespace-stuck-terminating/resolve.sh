#!/usr/bin/env bash
set -euo pipefail

NS="${TARGET_NAMESPACE:-go-api}"
DEPLOY="${TARGET_WORKLOAD:-go-api}"
FAULT="namespace-stuck-terminating"
MARK="labfault-$FAULT"
MON_NS="${MONITORING_NAMESPACE:-monitoring}"
LIB="$(cd "$(dirname "$0")/../_lib" && pwd)"
# shellcheck source=incidents/_lib/state.sh
. "$LIB/state.sh"

DELETED_NS="$(fault_state_get "$FAULT" deleted-namespace)"
LIVE_NS="$(fault_state_get "$FAULT" live-namespace)"
MOCKS_NS="$(fault_state_get "$FAULT" mocks-namespace)"
CRD="$(fault_state_get "$FAULT" crd)"

STAYS=""
if [ -z "$DELETED_NS" ] || [ -z "$CRD" ]; then
  echo "No record that this fault created any preview environment - leaving them in place."
else
  echo "Removing the preview environments..."
  # Nothing is left to act on the finalizers, so they go by hand. The API server
  # refuses a change to an object whose namespace is gone, which is what a
  # force-finalized namespace leaves behind, so that namespace is made again.
  LEFT="$(kubectl get "$CRD" -A -o 'jsonpath={range .items[*]}{.metadata.namespace} {.metadata.name}{"\n"}{end}' 2>/dev/null || true)"
  printf '%s\n' "$LEFT" | while read -r ns name; do
    [ -n "$name" ] || continue
    kubectl create namespace "$ns" >/dev/null 2>&1 || true
    kubectl -n "$ns" patch "$CRD" "$name" --type=merge -p '{"metadata":{"finalizers":null}}' >/dev/null 2>&1 || true
  done
  kubectl delete namespace "$DELETED_NS" "$LIVE_NS" "$MOCKS_NS" --ignore-not-found --timeout=120s >/dev/null 2>&1 || true
  kubectl delete crd "$CRD" --ignore-not-found --timeout=60s >/dev/null 2>&1 || true
  STAYS="$(kubectl get "namespace/$DELETED_NS" "namespace/$LIVE_NS" "namespace/$MOCKS_NS" "crd/$CRD" \
    --ignore-not-found -o name 2>/dev/null)" || STAYS="unknown, the cluster did not answer"
fi

# Drop the labfault-* annotations an earlier drill may have left behind.
# shellcheck source=incidents/_lib/marks.sh
. "$LIB/marks.sh"
clear_marks "$NS" "$DEPLOY"
kubectl delete prometheusrule "$MARK" labfault-silent -n "$MON_NS" --ignore-not-found 2>/dev/null || true
# The record is what lets a second run find the rest, so it goes last.
if [ -n "$STAYS" ]; then
  echo "Not everything is removed yet: $(printf '%s' "$STAYS" | tr '\n' ' ')"
  echo "  Run it again to finish: labctl incident resolve $FAULT"
  exit 0
fi
fault_state_clear "$FAULT"
echo "Resolved."
