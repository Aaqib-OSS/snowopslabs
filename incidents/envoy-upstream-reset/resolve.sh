#!/usr/bin/env bash
set -euo pipefail

NS="${TARGET_NAMESPACE:-go-api}"
APP="${TARGET_WORKLOAD:-go-api}"
SVC="$APP-canary"
FAULT="envoy-upstream-reset"
MARK="labfault-$FAULT"
MON_NS="${MONITORING_NAMESPACE:-monitoring}"
LIB="$(cd "$(dirname "$0")/../_lib" && pwd)"
# shellcheck source=incidents/_lib/state.sh
. "$LIB/state.sh"
# shellcheck source=incidents/_lib/marks.sh
. "$LIB/marks.sh"

ORIGINAL_PORTS="$(fault_state_get "$FAULT" original-ports)"

# Resolve also runs after a hand fix passes the check, so the Service is only
# touched while a port still declares the protocol the fault set. Removing the
# field, setting it to http or renaming the port are all left as they are.
if ! kubectl -n "$NS" get svc "$SVC" >/dev/null 2>&1; then
  echo "Service $NS/$SVC not found - nothing to restore."
else
  DECLARED="$(kubectl -n "$NS" get svc "$SVC" -o 'jsonpath={.spec.ports[*].appProtocol}' 2>/dev/null || true)"
  case "$DECLARED" in
    *grpc*)
      echo "Restoring the ports of $SVC..."
      if [ -n "$ORIGINAL_PORTS" ] && [ "$ORIGINAL_PORTS" != none ]; then
        kubectl -n "$NS" patch svc "$SVC" --type=json \
          -p "[{\"op\":\"replace\",\"path\":\"/spec/ports\",\"value\":$ORIGINAL_PORTS}]" >/dev/null ||
          echo "Could not restore the ports: remove appProtocol from the port by hand: kubectl -n $NS edit svc $SVC"
      else
        kubectl -n "$NS" patch svc "$SVC" --type=json \
          -p '[{"op":"remove","path":"/spec/ports/0/appProtocol"}]' >/dev/null ||
          echo "Could not remove appProtocol: edit the port by hand: kubectl -n $NS edit svc $SVC"
      fi
      ;;
    *) echo "Nothing to restore: no port of $SVC declares a protocol the app does not speak." ;;
  esac
fi

fault_state_clear "$FAULT"
clear_marks "$NS" "$APP"
kubectl delete prometheusrule "$MARK" labfault-silent -n "$MON_NS" --ignore-not-found >/dev/null 2>&1 || true
echo "Resolved."
