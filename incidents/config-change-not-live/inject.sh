#!/usr/bin/env bash
set -euo pipefail

NS="${TARGET_NAMESPACE:-go-api}"
DEPLOY="${TARGET_WORKLOAD:-go-api}"
FAULT="config-change-not-live"
# The app's settings, named as a team would name them.
CONFIG="$DEPLOY-settings"
# The upstream is another team's service. It runs the echo-server image the lab
# already has, and moves from the first Service name to the second.
UPSTREAM="pricing"
OLD_SVC="pricing"
NEW_SVC="pricing-v2"
OLD_URL="http://$OLD_SVC.$NS.svc.cluster.local:8080/"
NEW_URL="http://$NEW_SVC.$NS.svc.cluster.local:8080/"
IMAGE_NS="${UPSTREAM_IMAGE_NAMESPACE:-echo-server}"
IMAGE_DEPLOY="${UPSTREAM_IMAGE_WORKLOAD:-echo-server}"
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
LIB="$(cd "$SCRIPT_DIR/../_lib" && pwd)"
PROJECT_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"
MON_NS="${MONITORING_NAMESPACE:-monitoring}"
# Seconds for every wait here together. The run is stopped after five minutes,
# and an undo has to fit in what is left.
BUDGET=150
# shellcheck source=incidents/_lib/state.sh
. "$LIB/state.sh"
# shellcheck source=incidents/_lib/render.sh
. "$LIB/render.sh"
# shellcheck source=incidents/_lib/workload.sh
. "$LIB/workload.sh"

env_value() {
  kubectl -n "$NS" get deploy "$DEPLOY" \
    -o "jsonpath={.spec.template.spec.containers[0].env[?(@.name==\"UPSTREAM_URL\")]$1}" 2>/dev/null || true
}

# undo <message> - report why the inject stopped, put the lab back and fail.
undo() {
  echo "ERROR: $1" >&2
  echo "Undoing the change..." >&2
  bash "$SCRIPT_DIR/resolve.sh" >/dev/null 2>&1 || true
  exit 1
}

SELECTOR="$(workload_selector "$NS" "$DEPLOY")"

if [ -n "$(fault_state_get "$FAULT" upstream)" ]; then
  POD="$(running_pod "$NS" "$SELECTOR")"
  if [ -n "$POD" ] &&
    [ "$(kubectl -n "$NS" exec "$POD" -- printenv UPSTREAM_URL 2>/dev/null || true)" = "$OLD_URL" ]; then
    echo "Fault already injected - nothing to do."
    exit 0
  fi
  # A run that was fixed or left half way starts again from the lab's own state.
  bash "$SCRIPT_DIR/resolve.sh" >/dev/null 2>&1 || true
fi

TAKEN="$(kubectl -n "$NS" get "deploy/$UPSTREAM" "svc/$OLD_SVC" "svc/$NEW_SVC" "cm/$CONFIG" \
  --ignore-not-found -o name 2>/dev/null || true)"
if [ -n "$TAKEN" ]; then
  echo "ERROR: $NS already has objects this fault would overwrite: $(printf '%s' "$TAKEN" | tr '\n' ' ')" >&2
  echo "  Inject into another app, or remove them first." >&2
  exit 1
fi
if [ -n "$(env_value .valueFrom)" ]; then
  echo "ERROR: $NS/$DEPLOY already reads UPSTREAM_URL from another object, which this fault would replace." >&2
  echo "  See where: kubectl -n $NS set env deploy/$DEPLOY --list" >&2
  exit 1
fi
ORIG_URL="$(env_value .value)"

CONTAINER="$(kubectl -n "$NS" get deploy "$DEPLOY" -o 'jsonpath={.spec.template.spec.containers[0].name}' 2>/dev/null || true)"
if [ -z "$CONTAINER" ]; then
  echo "ERROR: deployment $NS/$DEPLOY not found." >&2
  echo "  Deploy the app first: labctl app deploy $DEPLOY" >&2
  exit 1
fi
REPLICAS="$(kubectl -n "$NS" get deploy "$DEPLOY" -o 'jsonpath={.spec.replicas}' 2>/dev/null || true)"
POD_PORT="$(kubectl -n "$NS" get deploy "$DEPLOY" -o 'jsonpath={.spec.template.spec.containers[0].ports[0].containerPort}' 2>/dev/null || true)"
# resolve.sh deletes the ConfigMaps the app reads that are not in this list.
if ! CONFIGS="$(kubectl -n "$NS" get cm -o 'jsonpath={.items[*].metadata.name}' 2>/dev/null)"; then
  echo "ERROR: could not list the ConfigMaps $NS has now, so they could not be told from this fault's." >&2
  echo "  Is the cluster reachable? kubectl -n $NS get cm" >&2
  exit 1
fi

# The upstream reuses the image echo-server runs, so no new image is pulled.
UPSTREAM_IMAGE="$(kubectl -n "$IMAGE_NS" get deploy "$IMAGE_DEPLOY" \
  -o 'jsonpath={.spec.template.spec.containers[0].image}' 2>/dev/null || true)"
if [ -z "$UPSTREAM_IMAGE" ]; then
  echo "ERROR: no image to run the upstream from: deployment $IMAGE_NS/$IMAGE_DEPLOY was not found." >&2
  echo "  Deploy it first: labctl app deploy $IMAGE_DEPLOY" >&2
  exit 1
fi

# Arm the paging rule first so the on-call drill measures real detection.
# Tolerate a missing prometheus operator: the fault still works unpaged.
render_rule "$SCRIPT_DIR/alerts/rule.yaml" | kubectl apply -n "$MON_NS" -f - >/dev/null 2>&1 ||
  echo "Note: the alert rule could not be installed (a lab without monitoring has none), so this incident does not page. The brief is your alert."

fault_state_save "$FAULT" "upstream=$UPSTREAM" "original-url=${ORIG_URL:-none}" \
  "settings=$CONFIG" "configs-before=${CONFIGS:-none}" "old-url=$OLD_URL" "new-url=$NEW_URL" \
  "replicas=${REPLICAS:-1}"

# Nothing printed here names the fault: the brief is fault.yaml's description
# and the page this armed.
echo "Rolling out $UPSTREAM to $NS..."
render_targeted "$SCRIPT_DIR/manifests/upstream.yaml" |
  sed -e "s|\${UPSTREAM_IMAGE}|$UPSTREAM_IMAGE|g" | kubectl -n "$NS" apply -f - >/dev/null
WAIT="$(time_left "$BUDGET" 90)"
if ! kubectl -n "$NS" rollout status "deploy/$UPSTREAM" "--timeout=${WAIT}s" >/dev/null 2>&1; then
  undo "$NS/$UPSTREAM did not become ready within ${WAIT}s. Check its pods: kubectl -n $NS get pods -l app=$UPSTREAM"
fi

# The app starts on the old address, read from its settings.
render_targeted "$SCRIPT_DIR/manifests/settings.yaml" |
  sed -e "s|\${CONFIG}|$CONFIG|g" -e "s|\${ADDRESS}|$OLD_URL|g" | kubectl -n "$NS" apply -f - >/dev/null
kubectl -n "$NS" set env "deploy/$DEPLOY" -c "$CONTAINER" "--from=configmap/$CONFIG" >/dev/null
WAIT="$(time_left "$BUDGET" 120)"
if ! kubectl -n "$NS" rollout status "deploy/$DEPLOY" "--timeout=${WAIT}s" >/dev/null 2>&1; then
  undo "$NS/$DEPLOY did not finish rolling out within ${WAIT}s. Check its pods: kubectl -n $NS get pods"
fi

# app_answers - succeed when a request to a running pod of the app gets a 2xx.
app_answers() {
  POD="$(running_pod "$NS" "$SELECTOR")"
  [ -n "$POD" ] && pod_get_ok "$NS" "$POD" "${POD_PORT:-8080}" "/"
}

# The move must break an app that works, so it waits for a 200 first.
# FAULT_WAIT_SECONDS=0 skips this wait and the one for the symptom.
WAIT="$(time_left "$BUDGET" "${FAULT_WAIT_SECONDS:-45}")"
if [ "$WAIT" -gt 0 ]; then
  end=$((SECONDS + WAIT))
  until app_answers; do
    [ "$SECONDS" -lt "$end" ] ||
      undo "$NS/$DEPLOY did not answer 200 on / within ${WAIT}s with its upstream in place."
    sleep 3
  done
fi

# The move: the new address goes into the settings, the old Service goes, and
# the upstream's pod is replaced. An open connection outlives its Service, so
# without the last step the app would go on using the one it has.
kubectl -n "$NS" patch configmap "$CONFIG" --type=merge -p "{\"data\":{\"UPSTREAM_URL\":\"$NEW_URL\"}}" >/dev/null
kubectl -n "$NS" delete svc "$OLD_SVC" --ignore-not-found >/dev/null
kubectl -n "$NS" rollout restart "deploy/$UPSTREAM" >/dev/null
WAIT="$(time_left "$BUDGET" 60)"
if ! kubectl -n "$NS" rollout status "deploy/$UPSTREAM" "--timeout=${WAIT}s" >/dev/null 2>&1; then
  undo "$NS/$UPSTREAM did not finish its own rollout within ${WAIT}s."
fi

# Requests make the failures visible on the dashboards and fire the page.
SVC_PORT="$(kubectl -n "$NS" get svc "$DEPLOY" -o 'jsonpath={.spec.ports[0].port}' 2>/dev/null || true)"
TRAFFIC_PROFILE=steady \
  TRAFFIC_TARGET="http://$DEPLOY.$NS.svc.cluster.local:${SVC_PORT:-8080}/" \
  TRAFFIC_RPS="${FAULT_RPS:-10}" \
  TRAFFIC_DURATION="${FAULT_DURATION:-30m}" \
  bash "$PROJECT_ROOT/src/services/traffic/start.sh" >/dev/null 2>&1 ||
  echo "Note: traffic generator not started - run 'labctl traffic start --app $DEPLOY' to see the errors."

# Return once a request to the app fails, so the first status check sees it.
WAIT="$(time_left "$BUDGET" "${FAULT_WAIT_SECONDS:-45}")"
if [ "$WAIT" -gt 0 ]; then
  end=$((SECONDS + WAIT))
  while app_answers; do
    [ "$SECONDS" -lt "$end" ] ||
      undo "$NS/$DEPLOY still answers after the move, so the fault shows nothing."
    sleep 3
  done
fi
echo "Done."
