#!/usr/bin/env bash
# Passes (exit 0) when the fault is resolved: the canary Service exists with
# endpoints, its pods still carry the istio-proxy sidecar, and every request
# from the meshed load client to the Service returns 200.
#
# It grades the outcome, so removing the declared protocol, setting it to http
# or renaming the port all pass. Taking the app out of the mesh makes the
# requests succeed by giving up the mesh, and fails on the sidecar check.
set -euo pipefail

NS="${TARGET_NAMESPACE:-go-api}"
APP="${TARGET_WORKLOAD:-go-api}"
SVC="$APP-canary"
REQUESTS="${CHECK_REQUESTS:-10}"

if ! kubectl -n "$NS" get svc "$SVC" >/dev/null 2>&1; then
  echo "FAIL: Service $NS/$SVC not found, so the load client has nothing to call." >&2
  echo "  Stuck? '${LAB_HINT_COMMAND:-labctl incident hint}' walks you in.${LAB_HINT_COST:+ Each hint costs ${LAB_HINT_COST}% of the score.}" >&2
  exit 1
fi

ENDPOINTS="$(kubectl -n "$NS" get endpoints "$SVC" -o 'jsonpath={.subsets[*].addresses[*].ip}' 2>/dev/null || true)"
if [ -z "$ENDPOINTS" ]; then
  echo "FAIL: Service $NS/$SVC has no endpoints, so no pod can answer." >&2
  exit 1
fi

# Every pod behind the Service must still be in the mesh.
PODS="$(kubectl -n "$NS" get pods -l "app=$SVC" --field-selector=status.phase=Running \
  -o 'jsonpath={range .items[*]}{.metadata.name}{"="}{.spec.initContainers[*].name}{" "}{.spec.containers[*].name}{"\n"}{end}' 2>/dev/null || true)"
if [ -z "$PODS" ]; then
  echo "FAIL: no Running pod of $NS/$SVC (label app=$SVC)." >&2
  exit 1
fi
UNMESHED=""
while IFS= read -r line; do
  [ -n "$line" ] || continue
  case "$line" in
    *istio-proxy*) ;;
    *) UNMESHED="$UNMESHED ${line%%=*}" ;;
  esac
done <<EOF2
$PODS
EOF2
if [ -n "$UNMESHED" ]; then
  echo "FAIL: these pods of $SVC have no istio-proxy sidecar:$UNMESHED" >&2
  echo "  Requests may work, but the workload is outside the mesh. The fix has to keep it in." >&2
  exit 1
fi

# The meshed load client is the caller: a request from anywhere else does not
# go through a sidecar.
CLIENT="$(kubectl -n "$NS" get pods -l "app=$APP-canary-client" --field-selector=status.phase=Running \
  -o 'jsonpath={.items[0].metadata.name}' 2>/dev/null || true)"
if [ -z "$CLIENT" ]; then
  echo "FAIL: no Running pod of $APP-canary-client in $NS to send requests from." >&2
  echo "  It is part of the mesh-traffic-management scenario: labctl scenario up mesh-traffic-management --force" >&2
  exit 1
fi

PORT="$(kubectl -n "$NS" get svc "$SVC" -o 'jsonpath={.spec.ports[0].port}' 2>/dev/null || true)"
URL="http://$SVC.$NS.svc.cluster.local:${PORT:-80}/"

# The k6 container sends the requests: its traffic goes through the pod's
# sidecar, as the app's would. The sidecar's own container is exempt from that
# redirect, so a request from it is plaintext and STRICT mTLS refuses it.
if [ -z "$(kubectl -n "$NS" exec "$CLIENT" -c k6 -- sh -c 'command -v wget' 2>/dev/null || true)" ]; then
  echo "FAIL: $CLIENT has no wget in its k6 container, so the check cannot send a request." >&2
  exit 1
fi

FAILED=0
LAST=""
i=0
while [ "$i" -lt "$REQUESTS" ]; do
  i=$((i + 1))
  # wget -S prints the status line; it exits non-zero on any non-2xx answer.
  if OUT="$(kubectl -n "$NS" exec "$CLIENT" -c k6 -- wget -S -q -O /dev/null -T 5 "$URL" 2>&1)"; then
    continue
  fi
  FAILED=$((FAILED + 1))
  CODE="$(printf '%s\n' "$OUT" | sed -n 's/.*HTTP\/[0-9.]* \([0-9][0-9][0-9]\).*/\1/p' | tail -1)"
  LAST="HTTP ${CODE:-000}"
done

if [ "$FAILED" -gt 0 ]; then
  echo "FAIL: $FAILED of $REQUESTS requests from $CLIENT to $URL did not return 200 (last: $LAST)." >&2
  echo "  The pods are Ready, so look at what the mesh does with the request. Stuck? '${LAB_HINT_COMMAND:-labctl incident hint}' walks you in.${LAB_HINT_COST:+ Each hint costs ${LAB_HINT_COST}% of the score.}" >&2
  exit 1
fi

echo "OK: $REQUESTS of $REQUESTS requests from the meshed client to $SVC returned 200, and its pods are still in the mesh."
