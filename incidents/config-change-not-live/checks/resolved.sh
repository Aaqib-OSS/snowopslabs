#!/usr/bin/env bash
# Passes (exit 0) when the fault is resolved: requests that need the upstream
# succeed, the app still reads its address from a ConfigMap, that ConfigMap
# holds the new address, and every running pod was started with it.
#
# Any way of replacing the pods passes, and so does a new ConfigMap. Putting the
# old address back, typing the new one into the Deployment, bringing the old
# Service back under pods that still call it, or dropping the call fails.
set -euo pipefail
NS="${TARGET_NAMESPACE:-go-api}"
DEPLOY="${TARGET_WORKLOAD:-go-api}"
FAULT="config-change-not-live"
REQUESTS=10

LIB="$(cd "$(dirname "$0")/../../_lib" && pwd)"
# shellcheck source=incidents/_lib/assert.sh
. "$LIB/assert.sh"
# shellcheck source=incidents/_lib/state.sh
. "$LIB/state.sh"
# shellcheck source=incidents/_lib/workload.sh
. "$LIB/workload.sh"

assert_workload_healthy "$NS" "$DEPLOY"

recorded=0
fault_recorded "$FAULT" || recorded=$?
if [ "$recorded" -eq 2 ]; then
  echo "FAIL: could not read the state of the lab. Is the cluster reachable? kubectl get nodes" >&2
  exit 1
fi
# With no record nothing was moved: a healthy rollout is the answer.
if [ "$recorded" -ne 0 ]; then
  echo "OK: $NS/$DEPLOY has rolled out, $DESIRED_REPLICAS/$DESIRED_REPLICAS replicas ready."
  exit 0
fi
OLD_URL="$(fault_state_get "$FAULT" old-url)"
if [ -z "$OLD_URL" ]; then
  echo "FAIL: could not read the state of the lab. Is the cluster reachable? kubectl get nodes" >&2
  exit 1
fi
assert_replicas_kept "$NS" "$DEPLOY" "$(fault_state_get "$FAULT" replicas)"

deploy_get() {
  kubectl -n "$NS" get deploy "$DEPLOY" -o "jsonpath={.spec.template.spec.containers[0]$1}" 2>/dev/null || true
}

# Where the Deployment takes the address from: one key of a ConfigMap, a whole
# ConfigMap, or a value typed into the Deployment.
KEY=UPSTREAM_URL
CONFIG="$(deploy_get '.env[?(@.name=="UPSTREAM_URL")].valueFrom.configMapKeyRef.name')"
TYPED="$(deploy_get '.env[?(@.name=="UPSTREAM_URL")].value')"
if [ -n "$CONFIG" ]; then
  KEY="$(deploy_get '.env[?(@.name=="UPSTREAM_URL")].valueFrom.configMapKeyRef.key')"
elif [ -z "$TYPED" ]; then
  for cm in $(deploy_get '.envFrom[*].configMapRef.name'); do
    if [ -n "$(kubectl -n "$NS" get cm "$cm" -o 'jsonpath={.data.UPSTREAM_URL}' 2>/dev/null || true)" ]; then
      CONFIG="$cm"
    fi
  done
fi
if [ -z "$CONFIG" ] && [ -z "$TYPED" ]; then
  echo "FAIL: $NS/$DEPLOY has no UPSTREAM_URL, so it no longer asks for prices." >&2
  echo "  The app needs that service. Let it read UPSTREAM_URL from its settings again." >&2
  exit 1
fi

PORT="$(kubectl -n "$NS" get svc "$DEPLOY" -o 'jsonpath={.spec.ports[0].port}' 2>/dev/null || true)"
if [ -z "$PORT" ]; then
  echo "FAIL: could not read the port of Service $NS/$DEPLOY to send requests to." >&2
  echo "  Is the cluster reachable? kubectl -n $NS get svc $DEPLOY" >&2
  exit 1
fi
# Asked through the Service, so the requests are spread over every pod.
failed=0
i=0
while [ "$i" -lt "$REQUESTS" ]; do
  if ! BODY="$(kubectl get --raw "/api/v1/namespaces/$NS/services/$DEPLOY:$PORT/proxy/" --request-timeout=3s 2>/dev/null)"; then
    failed=$((failed + 1))
  else
    # A 200 counts only if the call to the upstream happened.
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
  echo "FAIL: $failed of $REQUESTS requests to $NS/$DEPLOY failed." >&2
  echo "  The error in the response says what the app tried to reach. Stuck? '${LAB_HINT_COMMAND:-labctl incident hint}' walks you in.${LAB_HINT_COST:+ Each hint costs ${LAB_HINT_COST}% of the score.}" >&2
  exit 1
fi

# Checked after the requests, so a learner still chasing the outage is told
# about the symptom only.
if [ -z "$CONFIG" ]; then
  echo "FAIL: requests work now, but the address is typed into $NS/$DEPLOY and its settings are no longer read." >&2
  echo "  The next change to the settings would do nothing. Read UPSTREAM_URL from the ConfigMap again:" >&2
  echo "    kubectl -n $NS set env deploy/$DEPLOY --from=configmap/$(fault_state_get "$FAULT" settings)" >&2
  exit 1
fi
WANT="$(kubectl -n "$NS" get cm "$CONFIG" -o "jsonpath={.data.${KEY//./\\.}}" 2>/dev/null || true)"
if [ -z "$WANT" ]; then
  echo "FAIL: requests work now, but the ConfigMap $CONFIG has no $KEY, so the next pod cannot start." >&2
  exit 1
fi
# host_of <url> - the host and port, the part that names where the app calls.
host_of() {
  printf '%s' "$1" | sed -e 's|^[a-z]*://||' -e 's|/.*$||'
}
# service_of <url> - the Service behind a URL as <name>.<namespace>, whichever of
# its DNS names the URL uses.
service_of() {
  host="$(host_of "$1" | sed -e 's|:.*$||' -e 's|\.$||' -e 's|\.svc\..*$||' -e 's|\.svc$||')"
  case "$host" in *.*) ;; *) host="$host.$NS" ;; esac
  printf '%s' "$host"
}
if [ "$(service_of "$WANT")" = "$(service_of "$OLD_URL")" ]; then
  echo "FAIL: requests work now, but the settings point at $(host_of "$OLD_URL") again, the address the pricing team is retiring." >&2
  echo "  Put the new address back in $CONFIG and get the app to use it." >&2
  exit 1
fi

if ! PODS="$(kubectl -n "$NS" get pods -l "$(workload_selector "$NS" "$DEPLOY")" --field-selector=status.phase=Running \
  -o 'jsonpath={range .items[*]}{.metadata.name} {.metadata.deletionTimestamp}{"\n"}{end}' 2>/dev/null |
  awk 'NF == 1 { print $1 }')" || [ -z "$PODS" ]; then
  echo "FAIL: no pod of $NS/$DEPLOY is running to read the settings from." >&2
  exit 1
fi
for pod in $PODS; do
  GOT="$(kubectl -n "$NS" exec "$pod" -- printenv UPSTREAM_URL 2>/dev/null || true)"
  if [ "$GOT" != "$WANT" ]; then
    echo "FAIL: requests work now, but $pod runs with UPSTREAM_URL=${GOT:-nothing} and the settings say $WANT." >&2
    echo "  Make every pod run what the settings say." >&2
    exit 1
  fi
done

echo "OK: $REQUESTS of $REQUESTS requests succeeded, and every pod of $NS/$DEPLOY runs the address in $CONFIG."
