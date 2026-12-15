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
  echo "  Stuck? 'labctl incident hint' walks you in." >&2
  exit 1
fi

ENDPOINTS="$(kubectl -n "$NS" get endpoints "$SVC" -o 'jsonpath={.subsets[*].addresses[*].ip}' 2>/dev/null || true)"
if [ -z "$ENDPOINTS" ]; then
  echo "FAIL: Service $NS/$SVC has no endpoints, so no pod can answer." >&2
  exit 1
fi

# Every pod behind the Service must still be in the mesh.
PODS="$(kubectl -n "$NS" get pods -l "app=$SVC" --field-selector=status.phase=Running \
  -o 'jsonpath={range .items[*]}{.metadata.name}{"="}{.spec.containers[*].name}{"\n"}{end}' 2>/dev/null || true)"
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

# The sidecar container has curl; the k6 container's busybox wget is the
# fallback and exits non-zero on any non-2xx status.
CTR=""
TOOL=""
if [ -n "$(kubectl -n "$NS" exec "$CLIENT" -c istio-proxy -- sh -c 'command -v curl' 2>/dev/null || true)" ]; then
  CTR=istio-proxy
  TOOL=curl
elif [ -n "$(kubectl -n "$NS" exec "$CLIENT" -c k6 -- sh -c 'command -v wget' 2>/dev/null || true)" ]; then
  CTR=k6
  TOOL=wget
else
  echo "FAIL: $CLIENT has neither curl in istio-proxy nor wget in k6, so the check cannot send a request." >&2
  exit 1
fi

FAILED=0
LAST=""
i=0
while [ "$i" -lt "$REQUESTS" ]; do
  i=$((i + 1))
  if [ "$TOOL" = curl ]; then
    CODE="$(kubectl -n "$NS" exec "$CLIENT" -c "$CTR" -- curl -s -o /dev/null -w '%{http_code}' --max-time 5 "$URL" 2>/dev/null || true)"
    [ "$CODE" = 200 ] || {
      FAILED=$((FAILED + 1))
      LAST="HTTP ${CODE:-000}"
    }
  elif ! kubectl -n "$NS" exec "$CLIENT" -c "$CTR" -- wget -q -O /dev/null -T 5 "$URL" >/dev/null 2>&1; then
    FAILED=$((FAILED + 1))
    LAST="a non-2xx answer or no answer"
  fi
done

if [ "$FAILED" -gt 0 ]; then
  echo "FAIL: $FAILED of $REQUESTS requests from $CLIENT to $URL did not return 200 (last: $LAST)." >&2
  echo "  The pods are Ready, so look at what the mesh does with the request. Stuck? 'labctl incident hint' walks you in." >&2
  exit 1
fi

echo "OK: $REQUESTS of $REQUESTS requests from the meshed client to $SVC returned 200, and its pods are still in the mesh."
