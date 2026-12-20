#!/usr/bin/env bash
set -euo pipefail

NS="${TARGET_NAMESPACE:-go-api}"
APP="${TARGET_WORKLOAD:-go-api}"
# The Service the scenario's meshed load client calls.
SVC="$APP-canary"
FAULT="envoy-upstream-reset"
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
LIB="$(cd "$SCRIPT_DIR/../_lib" && pwd)"
# shellcheck source=incidents/_lib/state.sh
. "$LIB/state.sh"
# shellcheck source=incidents/_lib/render.sh
. "$LIB/render.sh"

if ! kubectl -n "$NS" get svc "$SVC" >/dev/null 2>&1; then
  echo "ERROR: Service $NS/$SVC not found." >&2
  echo "  This fault runs on the mesh scenario's canary Service: labctl scenario up mesh-traffic-management" >&2
  exit 1
fi

# Guard on the fault itself, not on its record: a record can outlive a hand
# fix, and a guard on it then refuses to inject on a healthy Service.
if [ "$(kubectl -n "$NS" get svc "$SVC" -o 'jsonpath={.spec.ports[0].appProtocol}' 2>/dev/null || true)" = grpc ]; then
  echo "Fault already injected - nothing to do."
  exit 0
fi
ORIGINAL_PORTS="$(kubectl -n "$NS" get svc "$SVC" -o 'jsonpath={.spec.ports}' 2>/dev/null || true)"

# Arm the paging rule first so the on-call drill measures real detection.
# Tolerate a missing prometheus operator: the fault still works unpaged.
MON_NS="${MONITORING_NAMESPACE:-monitoring}"
render_rule "$SCRIPT_DIR/alerts/rule.yaml" | kubectl apply -n "$MON_NS" -f - >/dev/null 2>&1 ||
  echo "Note: the alert rule could not be installed (a lab without monitoring has none), so this incident does not page. The brief is your alert."

echo "Applying a configuration change to $NS/$SVC..."
fault_state_save "$FAULT" "original-ports=${ORIGINAL_PORTS:-none}"
kubectl -n "$NS" patch svc "$SVC" --type=json \
  -p '[{"op":"add","path":"/spec/ports/0/appProtocol","value":"grpc"}]' >/dev/null

# The proxies pick the change up from the control plane within seconds, with
# no restart. Return once a request from the load client fails, so the first
# status check sees the fault. FAULT_WAIT_SECONDS=0 skips the wait.
WAIT_SECONDS="${FAULT_WAIT_SECONDS:-60}"
PORT="$(kubectl -n "$NS" get svc "$SVC" -o 'jsonpath={.spec.ports[0].port}' 2>/dev/null || true)"
waited=0
while [ "$waited" -lt "$WAIT_SECONDS" ]; do
  CLIENT="$(kubectl -n "$NS" get pods -l "app=$APP-canary-client" --field-selector=status.phase=Running \
    -o 'jsonpath={.items[0].metadata.name}' 2>/dev/null || true)"
  [ -n "$CLIENT" ] || break
  kubectl -n "$NS" exec "$CLIENT" -c k6 -- \
    wget -q -O /dev/null -T 3 "http://$SVC.$NS.svc.cluster.local:${PORT:-80}/" >/dev/null 2>&1 || break
  sleep 3
  waited=$((waited + 3))
done
echo "Done."
