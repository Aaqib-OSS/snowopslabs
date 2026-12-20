#!/usr/bin/env bash
# Passes (exit 0) when the fault is resolved: the app still calls the upstream
# by the name of a Service that routes to it, it either looks that name up again
# or the Service is not headless, and "/" through the app's Service answers 200
# every time.
#
# It reads the configuration and sends requests; it changes nothing. A restart
# of the app alone works until the next redeploy of the upstream, so it fails on
# the settings. Removing the upstream call, or pointing it at an address or at
# another Service, also fails.
set -euo pipefail
NS="${TARGET_NAMESPACE:-go-api}"
DEPLOY="${TARGET_WORKLOAD:-go-api}"
UPSTREAM_NAME="inventory"
REQUESTS=10

LIB="$(cd "$(dirname "$0")/../../_lib" && pwd)"
# shellcheck source=/dev/null
. "$LIB/assert.sh"
# shellcheck source=/dev/null
. "$LIB/workload.sh"

assert_workload_healthy "$NS" "$DEPLOY"

env_value() {
  kubectl -n "$NS" get deploy "$DEPLOY" \
    -o "jsonpath={.spec.template.spec.containers[0].env[?(@.name==\"$1\")]$2}" 2>/dev/null || true
}

URL="$(env_value UPSTREAM_URL .value)"
if [ -z "$URL" ]; then
  echo "FAIL: $NS/$DEPLOY has no UPSTREAM_URL, so it no longer calls its upstream." >&2
  echo "  The app needs that dependency. Put UPSTREAM_URL back and fix what stops the call." >&2
  exit 1
fi

# The Service the URL names: <service>[.<namespace>[.svc...]].
HOST="${URL#*://}"
HOST="${HOST%%/*}"
HOST="${HOST%%:*}"
SVC="${HOST%%.*}"
SVC_NS="$NS"
case "$HOST" in
  *[!0-9.]* | '') ;;
  *)
    echo "FAIL: UPSTREAM_URL calls the address $HOST, which belongs to one pod and goes away with it." >&2
    echo "  Call the upstream by the name of a Service instead." >&2
    exit 1
    ;;
esac
case "$HOST" in
  *.*)
    REST="${HOST#*.}"
    SVC_NS="${REST%%.*}"
    ;;
esac
if [ "$SVC_NS" != "$NS" ]; then
  echo "FAIL: UPSTREAM_URL names $HOST, in namespace $SVC_NS, and not the upstream in $NS." >&2
  echo "  Point it at the upstream's Service name again." >&2
  exit 1
fi

if ! CLUSTER_IP="$(kubectl -n "$NS" get svc "$SVC" -o 'jsonpath={.spec.clusterIP}' 2>/dev/null)" || [ -z "$CLUSTER_IP" ]; then
  echo "FAIL: UPSTREAM_URL names $HOST, and there is no Service $SVC in $NS to read." >&2
  echo "  Point it at the upstream's Service name again: kubectl -n $NS get svc" >&2
  exit 1
fi

# The Service must route to the upstream's own pods.
SVC_SELECTOR="$(kubectl -n "$NS" get svc "$SVC" \
  -o 'go-template={{range $k, $v := .spec.selector}}{{$k}}={{$v}},{{end}}' 2>/dev/null | sed 's/,$//' || true)"
BACKENDS=""
if [ -n "$SVC_SELECTOR" ]; then
  BACKENDS="$(kubectl -n "$NS" get pods -l "$SVC_SELECTOR" -o name 2>/dev/null || true)"
fi
if [ -z "$BACKENDS" ] || printf '%s\n' "$BACKENDS" | grep -v -q -e "^pod/$UPSTREAM_NAME-"; then
  echo "FAIL: Service $SVC does not route to the pods of $UPSTREAM_NAME, so the app is not calling its upstream." >&2
  echo "  Point UPSTREAM_URL at a Service that selects them: kubectl -n $NS get pods -l app=$UPSTREAM_NAME" >&2
  exit 1
fi

PORT="$(kubectl -n "$NS" get svc "$DEPLOY" -o 'jsonpath={.spec.ports[0].port}' 2>/dev/null || true)"
if [ -z "$PORT" ]; then
  echo "FAIL: could not read the port of Service $NS/$DEPLOY to send requests to." >&2
  echo "  Is the cluster reachable? kubectl -n $NS get svc $DEPLOY" >&2
  exit 1
fi

# Asked through the Service, so the requests are spread over every pod. A
# request to a dead address hangs, so each gets 4s and ten fit in the minute.
failed=0
i=0
while [ "$i" -lt "$REQUESTS" ]; do
  if ! BODY="$(kubectl get --raw "/api/v1/namespaces/$NS/services/$DEPLOY:$PORT/proxy/" --request-timeout=4s 2>/dev/null)"; then
    failed=$((failed + 1))
  else
    # A 200 counts only if the call to the upstream happened: an image older
    # than UPSTREAM_URL ignores it and answers without calling anything.
    case "$BODY" in
      *'"upstreamStatus"'*) ;;
      *)
        echo "FAIL: $NS/$DEPLOY answers without calling its upstream." >&2
        echo "  Its image predates UPSTREAM_URL. Rebuild it: labctl app build $DEPLOY && labctl app deploy $DEPLOY" >&2
        exit 1
        ;;
    esac
  fi
  i=$((i + 1))
done
if [ "$failed" -gt 0 ]; then
  echo "FAIL: $failed of $REQUESTS requests to Service $NS/$DEPLOY failed." >&2
  echo "  The upstream is healthy when called from another pod, so look at how the app reaches it." >&2
  exit 1
fi
# Checked after the requests, so a learner still chasing the outage sees the
# symptom. A headless Service gives out pod IPs. An app that keeps the first answer
# keeps an address that is gone after the upstream's next redeploy.
RESOLVE="$(env_value UPSTREAM_RESOLVE .value)"
if [ "$RESOLVE" = once ] && [ "$CLUSTER_IP" = None ]; then
  echo "FAIL: requests work now, but $NS/$DEPLOY looks up $HOST once, at start, and the name gives out pod IPs." >&2
  echo "  It breaks again the next time the upstream's pod is replaced. Make it look the name up on every request, or call a Service with a stable IP." >&2
  echo "  Stuck? '${LAB_HINT_COMMAND:-labctl incident hint}' walks you in.${LAB_HINT_COST:+ Each hint costs ${LAB_HINT_COST}% of the score.}" >&2
  exit 1
fi

echo "OK: $REQUESTS of $REQUESTS requests to $NS/$DEPLOY reached its upstream, which it reaches through $HOST."
