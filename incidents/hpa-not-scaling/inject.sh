#!/usr/bin/env bash
set -euo pipefail

NS="${TARGET_NAMESPACE:-go-api}"
DEPLOY="${TARGET_WORKLOAD:-go-api}"
FAULT="hpa-not-scaling"
# The autoscaler takes the workload's name, as the apps' own charts name it.
HPA="$DEPLOY"
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
LIB="$(cd "$SCRIPT_DIR/../_lib" && pwd)"
PROJECT_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"
MON_NS="${MONITORING_NAMESPACE:-monitoring}"
# Every wait shares this many seconds, which leaves room for the undo inside
# the engine's 5 minutes.
BUDGET=220
# shellcheck source=incidents/_lib/state.sh
. "$LIB/state.sh"
# shellcheck source=incidents/_lib/render.sh
. "$LIB/render.sh"
# shellcheck source=incidents/_lib/workload.sh
. "$LIB/workload.sh"

# "<name>|<CPU request>|<CPU limit>" for each container.
container_cpu() {
  kubectl -n "$NS" get deploy "$DEPLOY" \
    -o 'jsonpath={range .spec.template.spec.containers[*]}{.name}{"|"}{.resources.requests.cpu}{"|"}{.resources.limits.cpu}{"\n"}{end}' 2>/dev/null || true
}

undo() {
  echo "Undoing the change..." >&2
  bash "$SCRIPT_DIR/resolve.sh" >/dev/null 2>&1 ||
    echo "  The undo did not finish. Run it again: labctl incident resolve <incident name>" >&2
  exit 1
}

CONTAINERS="$(container_cpu)"
if [ -z "$CONTAINERS" ]; then
  echo "ERROR: deployment $NS/$DEPLOY not found." >&2
  echo "  Deploy the app first: labctl app deploy $DEPLOY" >&2
  exit 1
fi
APP_CPU="$(printf '%s\n' "$CONTAINERS" | head -1)"
LIMIT="${APP_CPU##*|}"
REQUEST="${APP_CPU#*|}"
REQUEST="${REQUEST%|*}"

if [ -n "$(fault_state_get "$FAULT" autoscaler)" ]; then
  if [ -z "$REQUEST$LIMIT" ]; then
    echo "Fault already injected - nothing to do."
    exit 0
  fi
  # A run that was fixed or left half way starts again from the lab's own state.
  # Without that, this run would record the wrong numbers as the originals.
  if ! bash "$SCRIPT_DIR/resolve.sh" >/dev/null 2>&1; then
    echo "ERROR: an earlier run of this incident could not be undone, so nothing was changed." >&2
    echo "  See that the cluster answers, then inject again: kubectl -n $NS get deploy $DEPLOY" >&2
    exit 1
  fi
  APP_CPU="$(container_cpu | head -1)"
  LIMIT="${APP_CPU##*|}"
  REQUEST="${APP_CPU#*|}"
  REQUEST="${REQUEST%|*}"
fi

# The autoscaler divides by the requests of all the pod's containers, so each
# needs one before the fault, or the fix would not bring the reading back. A
# container with only a limit gets a request equal to it.
NO_REQUEST="$(printf '%s\n' "$CONTAINERS" | awk -F'|' '$2 == "" && $3 == "" { print $1; exit }')"
if [ -n "$NO_REQUEST" ]; then
  echo "ERROR: container $NO_REQUEST of $NS/$DEPLOY sets no CPU request, so an autoscaler cannot work on its CPU use to begin with." >&2
  echo "  Give it one, or inject into another app: kubectl -n $NS set resources deploy/$DEPLOY -c $NO_REQUEST --requests=cpu=50m" >&2
  exit 1
fi

# Two autoscalers on one workload stop each other.
if kubectl -n "$NS" get hpa -o 'jsonpath={range .items[*]}{.spec.scaleTargetRef.name}{"\n"}{.metadata.name}{"\n"}{end}' 2>/dev/null |
  grep -qx "$DEPLOY"; then
  echo "ERROR: $NS/$DEPLOY already has a HorizontalPodAutoscaler, and this incident brings its own." >&2
  echo "  Remove it for the drill, or inject into another app: kubectl -n $NS get hpa" >&2
  exit 1
fi

if [ "$(kubectl get apiservice v1beta1.metrics.k8s.io \
  -o 'jsonpath={.status.conditions[?(@.type=="Available")].status}' 2>/dev/null || true)" != True ]; then
  echo "ERROR: this cluster has no working metrics API, which an autoscaler reads CPU use from." >&2
  echo "  A k3d lab has metrics-server. A kind lab needs it installed: https://github.com/kubernetes-sigs/metrics-server" >&2
  exit 1
fi

REPLICAS="$(kubectl -n "$NS" get deploy "$DEPLOY" -o 'jsonpath={.spec.replicas}' 2>/dev/null || true)"
case "$REPLICAS" in '' | *[!0-9]* | 0) REPLICAS=1 ;; esac

# Arm the paging rule first so the on-call drill measures real detection.
# Tolerate a missing prometheus operator: the fault still works unpaged.
render_rule "$SCRIPT_DIR/alerts/rule.yaml" | kubectl apply -n "$MON_NS" -f - >/dev/null 2>&1 ||
  echo "Note: the alert rule could not be installed (a lab without monitoring has none), so this incident does not page. The brief is your alert."

# record [key=value] - save what resolve.sh puts back, and a value more.
record() {
  fault_state_save "$FAULT" "autoscaler=$HPA" "min-replicas=$REPLICAS" \
    "original-request=${REQUEST:-none}" "original-limit=${LIMIT:-none}" "$@"
}
record

echo "Sending more traffic to $NS/$DEPLOY and rolling out its new release..."

SVC_PORT="$(kubectl -n "$NS" get svc "$DEPLOY" -o 'jsonpath={.spec.ports[0].port}' 2>/dev/null || true)"
TRAFFIC_PROFILE=steady \
  TRAFFIC_TARGET="http://$DEPLOY.$NS.svc.cluster.local:${SVC_PORT:-8080}/" \
  TRAFFIC_RPS="${FAULT_RPS:-120}" \
  TRAFFIC_DURATION="${FAULT_DURATION:-60m}" \
  bash "$PROJECT_ROOT/src/services/traffic/start.sh" >/dev/null 2>&1 || true

# Measure what the busiest pod uses under that load, so the autoscaler's target
# fits this app and this machine. kubectl top lags the load, so poll until the
# reading has changed three times and keep the largest.
SELECTOR="$(workload_selector "$NS" "$DEPLOY")"
pod_cpu_max() {
  max=0
  for cpu in $(kubectl top pod -n "$NS" -l "$SELECTOR" --no-headers 2>/dev/null | awk '{ print $2 }' || true); do
    m="$(cpu_millicores "$cpu")"
    [ "${m:-0}" -le "$max" ] || max="$m"
  done
  echo "$max"
}
DEMAND="$(pod_cpu_max)"
last="$DEMAND"
changes=0
tries=0
while [ "$changes" -lt 3 ] && [ "$tries" -lt 25 ] && [ "$SECONDS" -lt 130 ]; do
  sleep "${FAULT_SAMPLE_SECONDS:-3}"
  tries=$((tries + 1))
  now="$(pod_cpu_max)"
  if [ "$now" != "$last" ]; then
    changes=$((changes + 1))
    last="$now"
  fi
  [ "$now" -le "$DEMAND" ] || DEMAND="$now"
done

# Half of what one pod uses, as a percentage of its request: with the request
# back, the load is about twice the target and the autoscaler adds a replica.
REQUEST_M="$(cpu_millicores "${REQUEST:-$LIMIT}")"
TARGET=0
[ "${REQUEST_M:-0}" -eq 0 ] || TARGET=$((DEMAND * 50 / REQUEST_M))
[ "$TARGET" -le 80 ] || TARGET=80
if [ "$TARGET" -lt 5 ]; then
  echo "ERROR: $NS/$DEPLOY uses ${DEMAND}m of CPU under load against a request of ${REQUEST:-$LIMIT}, too little for an autoscaler to act on." >&2
  echo "  See that the load runs: kubectl -n traffic get pods" >&2
  echo "  If it does, inject again with FAULT_RPS set above its default of 120." >&2
  undo
fi
# The check asks for an autoscaler that would act on this much.
record "demand-millicores=$DEMAND" || undo

# Both go in one release. With only the request gone, Kubernetes would fill it
# in from the limit and the autoscaler would keep working.
OPS=""
for field in ${REQUEST:+requests} ${LIMIT:+limits}; do
  OPS="${OPS:+$OPS,}{\"op\":\"remove\",\"path\":\"/spec/template/spec/containers/0/resources/$field/cpu\"}"
done
kubectl -n "$NS" patch deploy "$DEPLOY" --type=json -p "[$OPS]" >/dev/null || undo
kubectl -n "$NS" rollout status "deploy/$DEPLOY" --timeout="$(time_left "$BUDGET" 90)s" >/dev/null 2>&1 || true

# It comes after the release, so any scaling it reports happened after a fix.
kubectl -n "$NS" apply -f - >/dev/null <<EOF || undo
apiVersion: autoscaling/v2
kind: HorizontalPodAutoscaler
metadata:
  name: $HPA
  namespace: $NS
  labels:
    app.kubernetes.io/name: $DEPLOY
spec:
  scaleTargetRef:
    apiVersion: apps/v1
    kind: Deployment
    name: $DEPLOY
  minReplicas: $REPLICAS
  maxReplicas: $((REPLICAS + 4))
  metrics:
    - type: Resource
      resource:
        name: cpu
        target:
          type: Utilization
          averageUtilization: $TARGET
EOF

# Return once the autoscaler has tried and failed, so the first look at it shows
# the symptom. A namespace whose LimitRange fills in a request never gets there.
# FAULT_WAIT_SECONDS=0 skips the wait.
WAIT_SECONDS="$(time_left "$BUDGET" "${FAULT_WAIT_SECONDS:-120}")"
WAIT_END=$((SECONDS + WAIT_SECONDS))
seen=""
while [ "$SECONDS" -lt "$WAIT_END" ] && [ -z "$seen" ]; do
  seen="$(kubectl -n "$NS" get hpa "$HPA" \
    -o 'go-template={{range .status.conditions}}{{if eq .type "ScalingActive"}}{{.message}}{{end}}{{end}}' 2>/dev/null |
    grep 'missing request for cpu' || true)"
  [ -n "$seen" ] || sleep 3
done
if [ "$WAIT_SECONDS" -gt 0 ] && [ -z "$seen" ]; then
  echo "ERROR: the autoscaler of $NS/$DEPLOY did not show the symptom within ${WAIT_SECONDS}s." >&2
  echo "  A LimitRange in the namespace can cause this: kubectl -n $NS get limitrange" >&2
  undo
fi
echo "Done. The release is out and the traffic goes on for ${FAULT_DURATION:-60m}."
