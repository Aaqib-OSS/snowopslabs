#!/usr/bin/env bash
# Passes (exit 0) when the fault is resolved: every replica is ready, the app
# still calls the upstream it was given by name, and requests to "/" through
# its Service succeed several times, each one reaching the upstream.
#
# It grades the outcome, so any resolver or name change that makes the call
# work passes: the cluster's own settings back, a full search list, or the
# fully qualified upstream name. A restart alone leaves the override in place
# and fails. So does dropping UPSTREAM_URL or pointing it at an IP.
set -euo pipefail
NS="${TARGET_NAMESPACE:-go-api}"
DEPLOY="${TARGET_WORKLOAD:-go-api}"
FAULT="dns-search-list-overridden"
REQUESTS=5

LIB="$(cd "$(dirname "$0")/../../_lib" && pwd)"
# shellcheck source=/dev/null
. "$LIB/assert.sh"
# shellcheck source=/dev/null
. "$LIB/state.sh"

assert_workload_healthy "$NS" "$DEPLOY"

# The service the app calls, as the fault recorded it: "echo-server.<ns>".
# With no record this is a lab the fault is not in, and only the requests count.
WANT="$(fault_state_get "$FAULT" upstream-host)"
if [ -n "$WANT" ]; then
  NOW="$(kubectl -n "$NS" get deploy "$DEPLOY" \
    -o 'jsonpath={.spec.template.spec.containers[0].env[?(@.name=="UPSTREAM_URL")].value}' 2>/dev/null || true)"
  HOST="${NOW#*://}"
  HOST="${HOST%%/*}"
  HOST="${HOST%%:*}"
  case "$HOST" in
    "$WANT" | "$WANT".*) ;;
    *)
      echo "FAIL: $NS/$DEPLOY no longer calls its upstream $WANT by name (UPSTREAM_URL is \"$NOW\")." >&2
      echo "  The app needs that dependency, by its name. Put UPSTREAM_URL back and fix what stops the lookup." >&2
      exit 1
      ;;
  esac
fi

SVC_PORT="$(kubectl -n "$NS" get svc "$DEPLOY" -o 'jsonpath={.spec.ports[0].port}' 2>/dev/null || true)"
if [ -z "$SVC_PORT" ]; then
  echo "FAIL: could not read the port of Service $NS/$DEPLOY. Is the cluster reachable?" >&2
  exit 1
fi

# Through the Service, several times, so every pod behind it is asked.
i=0
while [ "$i" -lt "$REQUESTS" ]; do
  if ! BODY="$(kubectl get --raw "/api/v1/namespaces/$NS/services/$DEPLOY:$SVC_PORT/proxy/" 2>/dev/null)"; then
    echo "FAIL: a request to / through Service $NS/$DEPLOY still fails." >&2
    echo "  Stuck? '${LAB_HINT_COMMAND:-labctl incident hint}' walks you in.${LAB_HINT_COST:+ Each hint costs ${LAB_HINT_COST}% of the score.}" >&2
    exit 1
  fi
  # A 200 counts only if the call to the upstream happened.
  case "$BODY" in
    *'"upstreamStatus"'*) ;;
    *)
      if [ -n "$WANT" ]; then
        echo "FAIL: $NS/$DEPLOY answers without calling its upstream, so the request proves nothing." >&2
        echo "  The app has to keep calling $WANT. Put UPSTREAM_URL back and fix the lookup instead." >&2
        exit 1
      fi
      ;;
  esac
  i=$((i + 1))
done
echo "OK: $NS/$DEPLOY answered $REQUESTS requests through its Service, each one calling its upstream."
