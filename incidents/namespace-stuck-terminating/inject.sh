#!/usr/bin/env bash
set -euo pipefail

FAULT="namespace-stuck-terminating"
# Two preview environments and the shared namespace their mocks run in. The
# first is deleted; the second stays in use.
DELETED_NS="preview-142"
LIVE_NS="preview-150"
MOCKS_NS="preview-mocks"
CRD="mockservices.previews.example.com"
IMAGE_NS="${UPSTREAM_IMAGE_NAMESPACE:-echo-server}"
IMAGE_DEPLOY="${UPSTREAM_IMAGE_WORKLOAD:-echo-server}"
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
LIB="$(cd "$SCRIPT_DIR/../_lib" && pwd)"
MON_NS="${MONITORING_NAMESPACE:-monitoring}"
# Seconds for every wait here together. The run is stopped after five minutes,
# and an undo has to fit in what is left.
BUDGET=110
# shellcheck source=incidents/_lib/state.sh
. "$LIB/state.sh"
# shellcheck source=incidents/_lib/render.sh
. "$LIB/render.sh"
# shellcheck source=incidents/_lib/participants.sh
. "$LIB/participants.sh"
# shellcheck source=incidents/_lib/workload.sh
. "$LIB/workload.sh"

deleted_phase() {
  kubectl get namespace "$DELETED_NS" -o 'jsonpath={.status.phase}' 2>/dev/null || true
}

if [ -n "$(fault_state_get "$FAULT" deleted-namespace)" ]; then
  if [ "$(deleted_phase)" = Terminating ]; then
    echo "Fault already injected - nothing to do."
    exit 0
  fi
  # A run that was fixed or left half way starts again from a clean lab.
  bash "$SCRIPT_DIR/resolve.sh" >/dev/null 2>&1 || true
fi

TAKEN="$(kubectl get "namespace/$DELETED_NS" "namespace/$LIVE_NS" "namespace/$MOCKS_NS" "crd/$CRD" \
  --ignore-not-found -o name 2>/dev/null || true)"
if [ -n "$TAKEN" ]; then
  echo "ERROR: the cluster already has objects this fault would overwrite: $(printf '%s' "$TAKEN" | tr '\n' ' ')" >&2
  echo "  Inject into a lab without them, or remove them first if nothing uses them." >&2
  exit 1
fi

# The mocks reuse the image echo-server runs, so no new image is pulled.
MOCK_IMAGE="$(kubectl -n "$IMAGE_NS" get deploy "$IMAGE_DEPLOY" \
  -o 'jsonpath={.spec.template.spec.containers[0].image}' 2>/dev/null || true)"
if [ -z "$MOCK_IMAGE" ]; then
  echo "ERROR: no image to run the previews' mocks from: deployment $IMAGE_NS/$IMAGE_DEPLOY was not found." >&2
  echo "  Deploy it first: labctl app deploy $IMAGE_DEPLOY" >&2
  exit 1
fi

# Arm the paging rule first so the on-call drill measures real detection.
# Tolerate a missing prometheus operator: the fault still works unpaged.
render_rule "$SCRIPT_DIR/alerts/rule.yaml" | kubectl apply -n "$MON_NS" -f - >/dev/null 2>&1 ||
  echo "Note: the alert rule could not be installed (a lab without monitoring has none), so this incident does not page. The brief is your alert."

fault_state_save "$FAULT" "deleted-namespace=$DELETED_NS" "live-namespace=$LIVE_NS" \
  "mocks-namespace=$MOCKS_NS" "crd=$CRD" "deleted-mock=pr-142-inventory" "live-mock=pr-150-inventory"

echo "Setting up the preview environments..."
kubectl apply -f "$SCRIPT_DIR/manifests/crd.yaml" >/dev/null
kubectl wait --for=condition=Established "crd/$CRD" "--timeout=$(time_left "$BUDGET" 60)s" >/dev/null
# A MockService whose definition was once force-deleted is still in the API
# server's store and comes back with the definition, already being deleted.
kubectl get "$CRD" -A -o 'jsonpath={range .items[*]}{.metadata.namespace} {.metadata.name}{"\n"}{end}' 2>/dev/null |
  while read -r ns name; do
    [ -n "$name" ] || continue
    kubectl create namespace "$ns" >/dev/null 2>&1 || true
    kubectl -n "$ns" patch "$CRD" "$name" --type=merge -p '{"metadata":{"finalizers":null}}' >/dev/null 2>&1 || true
  done
for pr in 142 150; do
  sed -e "s|\${PR}|$pr|g" -e "s|\${MOCK_IMAGE}|$MOCK_IMAGE|g" "$SCRIPT_DIR/manifests/preview.yaml" |
    kubectl apply -f - >/dev/null
done
grant_participants "$MOCKS_NS"
WAIT="$(time_left "$BUDGET" 90)"
if ! kubectl -n "$MOCKS_NS" rollout status deploy/pr-150-inventory "--timeout=${WAIT}s" >/dev/null 2>&1; then
  echo "ERROR: the previews' mocks did not become ready within ${WAIT}s. Check them: kubectl -n $MOCKS_NS get pods" >&2
  echo "Undoing the change..." >&2
  bash "$SCRIPT_DIR/resolve.sh" >/dev/null 2>&1 || true
  exit 1
fi

echo "Deleting the preview environment of the merged pull request..."
kubectl delete namespace "$DELETED_NS" --wait=false >/dev/null

# Return once the namespace says what it waits for, so the first status check
# sees it. FAULT_WAIT_SECONDS=0 skips the wait.
WAIT_SECONDS="$(time_left "$BUDGET" "${FAULT_WAIT_SECONDS:-60}")"
waited=0
seen=""
while [ "$waited" -lt "$WAIT_SECONDS" ] && [ "$seen" != True ]; do
  seen="$(kubectl get namespace "$DELETED_NS" \
    -o 'jsonpath={.status.conditions[?(@.type=="NamespaceFinalizersRemaining")].status}' 2>/dev/null || true)"
  if [ "$seen" != True ]; then
    sleep 2
    waited=$((waited + 2))
  fi
done
if [ "$WAIT_SECONDS" -gt 0 ] && [ "$seen" != True ]; then
  echo "ERROR: $DELETED_NS was not left Terminating within ${WAIT_SECONDS}s, so the fault shows nothing." >&2
  echo "Undoing the change..." >&2
  bash "$SCRIPT_DIR/resolve.sh" >/dev/null 2>&1 || true
  exit 1
fi
echo "Done."
