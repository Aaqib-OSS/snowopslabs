#!/usr/bin/env bash
set -euo pipefail

NS="${TARGET_NAMESPACE:-go-api}"
DEPLOY="${TARGET_WORKLOAD:-go-api}"
FAULT="stale-upstream-ip"
# The upstream is another team's service, named as one would be. It runs the
# echo-server image the lab already has, behind a headless Service.
UPSTREAM_NAME="inventory"
UPSTREAM_PORT=8080
UPSTREAM_ADDR="http://$UPSTREAM_NAME.$NS.svc.cluster.local:$UPSTREAM_PORT/"
IMAGE_NS="${UPSTREAM_IMAGE_NAMESPACE:-echo-server}"
IMAGE_DEPLOY="${UPSTREAM_IMAGE_WORKLOAD:-echo-server}"
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
LIB="$(cd "$SCRIPT_DIR/../_lib" && pwd)"
PROJECT_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"
# shellcheck source=incidents/_lib/state.sh
. "$LIB/state.sh"
# shellcheck source=incidents/_lib/render.sh
. "$LIB/render.sh"
# shellcheck source=incidents/_lib/workload.sh
. "$LIB/workload.sh"

env_value() {
  kubectl -n "$NS" get deploy "$DEPLOY" \
    -o "jsonpath={.spec.template.spec.containers[0].env[?(@.name==\"$1\")]$2}" 2>/dev/null || true
}

# exists <kind> - succeed when the upstream has an object of that kind.
exists() {
  [ -n "$(kubectl -n "$NS" get "$1" "$UPSTREAM_NAME" -o name 2>/dev/null || true)" ]
}

# upstream_pods - one "<name> <ip>" line for each pod of the upstream.
upstream_pods() {
  kubectl -n "$NS" get pods -l "app=$UPSTREAM_NAME" \
    -o 'jsonpath={range .items[*]}{.metadata.name} {.status.podIP}{"\n"}{end}' 2>/dev/null || true
}

# undo <message> - report why the inject stopped, put the lab back and fail.
undo() {
  echo "ERROR: $1" >&2
  echo "Undoing the change..." >&2
  bash "$SCRIPT_DIR/resolve.sh" >/dev/null 2>&1 || true
  exit 1
}

# With a record, the originals it holds are kept: the Deployment now carries
# the fault's settings, not the lab's.
if [ -n "$(fault_state_get "$FAULT" upstream)" ]; then
  if [ "$(env_value UPSTREAM_RESOLVE .value)" = once ] && exists deploy; then
    echo "Fault already injected - nothing to do."
    exit 0
  fi
  ORIG_URL="$(fault_state_get "$FAULT" original-url)"
  ORIG_RESOLVE="$(fault_state_get "$FAULT" original-resolve)"
else
  if exists deploy || exists svc; then
    echo "ERROR: $NS already has a Deployment or Service named $UPSTREAM_NAME, which would be overwritten." >&2
    echo "  Inject into a lab without it, or remove it first: kubectl -n $NS get deploy,svc $UPSTREAM_NAME" >&2
    exit 1
  fi
  ORIG_URL="$(env_value UPSTREAM_URL .value)"
  ORIG_RESOLVE="$(env_value UPSTREAM_RESOLVE .value)"
fi
ORIG_URL="${ORIG_URL:-none}"
ORIG_RESOLVE="${ORIG_RESOLVE:-none}"

SELECTOR="$(workload_selector "$NS" "$DEPLOY")"
POD_PORT="$(kubectl -n "$NS" get deploy "$DEPLOY" -o 'jsonpath={.spec.template.spec.containers[0].ports[0].containerPort}' 2>/dev/null || true)"

# An image older than the resolver setting would ignore it and the fault would
# never take effect, so nothing is changed until /version lists it.
POD="$(running_pod "$NS" "$SELECTOR")"
if [ -n "$POD" ]; then
  case "$(pod_get "$NS" "$POD" "${POD_PORT:-8080}" /version || true)" in
    *'"resolve-once"'*) ;;
    *)
      echo "ERROR: $NS/$DEPLOY cannot resolve its upstream once: /version does not list resolve-once, so its image is too old." >&2
      echo "  Rebuild it, then inject again: labctl app build $DEPLOY && labctl app deploy $DEPLOY" >&2
      exit 1
      ;;
  esac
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
MON_NS="${MONITORING_NAMESPACE:-monitoring}"
render_rule "$SCRIPT_DIR/alerts/rule.yaml" | kubectl apply -n "$MON_NS" -f - >/dev/null 2>&1 ||
  echo "Note: the alert rule could not be installed (a lab without monitoring has none), so this incident does not page. The brief is your alert."

fault_state_save "$FAULT" "upstream=$UPSTREAM_NAME" "original-url=$ORIG_URL" \
  "original-resolve=$ORIG_RESOLVE" "url=$UPSTREAM_ADDR"

# Nothing printed here names the fault: the brief is fault.yaml's description
# and the page this armed.
echo "Rolling out $UPSTREAM_NAME to $NS..."
render_targeted "$SCRIPT_DIR/manifests/upstream.yaml" |
  sed -e "s|\${UPSTREAM_IMAGE}|$UPSTREAM_IMAGE|g" | kubectl -n "$NS" apply -f - >/dev/null
if ! kubectl -n "$NS" rollout status "deploy/$UPSTREAM_NAME" --timeout=120s >/dev/null 2>&1; then
  undo "$NS/$UPSTREAM_NAME did not become ready within 120s. Check its pods: kubectl -n $NS get pods -l app=$UPSTREAM_NAME"
fi

# The app starts after the upstream is ready, so its name resolves to the pod.
kubectl -n "$NS" set env "deploy/$DEPLOY" "UPSTREAM_URL=$UPSTREAM_ADDR" UPSTREAM_RESOLVE=once >/dev/null
if ! kubectl -n "$NS" rollout status "deploy/$DEPLOY" --timeout=180s >/dev/null 2>&1; then
  undo "$NS/$DEPLOY did not finish rolling out within 180s. Check its pods: kubectl -n $NS get pods"
fi

# The redeploy below must break a service that works, so it waits for a 200.
# FAULT_WAIT_SECONDS=0 skips this wait and the one for the symptom.
BASELINE_SECONDS="${FAULT_WAIT_SECONDS:-60}"
waited=0
serving=""
while [ "$waited" -lt "$BASELINE_SECONDS" ] && [ -z "$serving" ]; do
  POD="$(running_pod "$NS" "$SELECTOR")"
  if [ -n "$POD" ] && pod_get_ok "$NS" "$POD" "${POD_PORT:-8080}" "/"; then
    serving=yes
  else
    sleep 3
    waited=$((waited + 3))
  fi
done
[ -n "$serving" ] || [ "$BASELINE_SECONDS" -eq 0 ] || undo "$NS/$DEPLOY did not answer 200 on / within ${BASELINE_SECONDS}s with its upstream in place."

# The upstream's team redeploys: its pod is replaced and takes a new IP. The
# old pod has to be gone before the app is asked anything.
OLD_POD="$(upstream_pods | awk 'NR == 1 { print $1 }')"
OLD_IP="$(upstream_pods | awk 'NR == 1 { print $2 }')"
kubectl -n "$NS" rollout restart "deploy/$UPSTREAM_NAME" >/dev/null
if ! kubectl -n "$NS" rollout status "deploy/$UPSTREAM_NAME" --timeout=120s >/dev/null 2>&1; then
  undo "$NS/$UPSTREAM_NAME did not finish its redeploy within 120s."
fi
waited=0
while [ "$waited" -lt 90 ] && upstream_pods | awk -v old="$OLD_POD" '$1 == old { found = 1 } END { exit !found }'; do
  sleep 2
  waited=$((waited + 2))
done
# A pod that took the old address over would answer the app, or refuse it
# differently, and the stale address would not be stale.
if [ -n "$OLD_IP" ]; then
  ALL_IPS="$(kubectl get pods -A -o 'jsonpath={.items[*].status.podIP}' 2>/dev/null || true)"
  case " $ALL_IPS " in
    *" $OLD_IP "*) undo "the address $OLD_IP the upstream had is held by another pod, so it is not free. Inject again." ;;
  esac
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
WAIT_SECONDS="${FAULT_WAIT_SECONDS:-60}"
waited=0
while [ "$waited" -lt "$WAIT_SECONDS" ]; do
  POD="$(running_pod "$NS" "$SELECTOR")"
  if [ -n "$POD" ] && ! pod_get_ok "$NS" "$POD" "${POD_PORT:-8080}" "/"; then
    break
  fi
  sleep 3
  waited=$((waited + 3))
done
echo "Done."
