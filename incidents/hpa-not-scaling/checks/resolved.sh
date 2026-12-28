#!/usr/bin/env bash
# Passes (exit 0) when the fault is resolved: an autoscaler still manages the
# workload with a minimum no higher than it had, it reads the pods' CPU use, and
# it has scaled the workload on that reading.
#
# It grades what the autoscaler does, so any request that gives it a reading it
# acts on passes, and so does a CPU target that needs no request. Scaling by
# hand, a higher minimum and a deleted autoscaler get more pods, or hide the
# error, with an autoscaler that still cannot work, and fail. So does one that
# reads the CPU and would never add a pod under the incident's load.
set -euo pipefail
NS="${TARGET_NAMESPACE:-go-api}"
DEPLOY="${TARGET_WORKLOAD:-go-api}"
FAULT="hpa-not-scaling"

LIB="$(cd "$(dirname "$0")/../../_lib" && pwd)"
# shellcheck source=/dev/null
. "$LIB/assert.sh"
# shellcheck source=/dev/null
. "$LIB/state.sh"
# shellcheck source=/dev/null
. "$LIB/workload.sh"

hint() {
  echo "  Stuck? '${LAB_HINT_COMMAND:-labctl incident hint}' walks you in.${LAB_HINT_COST:+ Each hint costs ${LAB_HINT_COST}% of the score.}" >&2
}

assert_scaled_up "$NS" "$DEPLOY"

recorded=0
fault_recorded "$FAULT" || recorded=$?
if [ "$recorded" -eq 2 ]; then
  echo "FAIL: could not read the lab's records. Is the cluster reachable?" >&2
  exit 1
fi
if [ "$recorded" -eq 1 ]; then
  assert_workload_healthy "$NS" "$DEPLOY"
  echo "OK: every replica of $NS/$DEPLOY is ready."
  exit 0
fi

# One line for the workload's autoscaler:
# name|min|max|desired|current|ScalingActive|CPU reading|its %|target %|target a pod|last scale
# Go templates read a status that is still null, where jsonpath filters fail.
if ! AUTOSCALERS="$(kubectl -n "$NS" get hpa -o "go-template={{range .items}}{{if eq .spec.scaleTargetRef.name \"$DEPLOY\"}}{{.metadata.name}}|{{.spec.minReplicas}}|{{.spec.maxReplicas}}|{{.status.desiredReplicas}}|{{.status.currentReplicas}}|{{range .status.conditions}}{{if eq .type \"ScalingActive\"}}{{.status}}{{end}}{{end}}|{{range .status.currentMetrics}}{{with .resource}}{{if eq .name \"cpu\"}}{{.current.averageValue}}{{end}}{{end}}{{with .containerResource}}{{if eq .name \"cpu\"}}{{.current.averageValue}}{{end}}{{end}}{{end}}|{{range .status.currentMetrics}}{{with .resource}}{{if eq .name \"cpu\"}}{{with .current.averageUtilization}}{{.}}{{end}}{{end}}{{end}}{{end}}|{{range .spec.metrics}}{{with .resource}}{{if eq .name \"cpu\"}}{{with .target.averageUtilization}}{{.}}{{end}}{{end}}{{end}}{{with .containerResource}}{{if eq .name \"cpu\"}}{{with .target.averageUtilization}}{{.}}{{end}}{{end}}{{end}}{{end}}|{{range .spec.metrics}}{{with .resource}}{{if eq .name \"cpu\"}}{{with .target.averageValue}}{{.}}{{end}}{{end}}{{end}}{{with .containerResource}}{{if eq .name \"cpu\"}}{{with .target.averageValue}}{{.}}{{end}}{{end}}{{end}}{{end}}|{{with .status.lastScaleTime}}{{.}}{{end}}{{\"\\n\"}}{{end}}{{end}}" 2>/dev/null)"; then
  echo "FAIL: could not read the autoscalers in $NS. Is the cluster reachable?" >&2
  exit 1
fi
if [ -z "$AUTOSCALERS" ]; then
  echo "FAIL: $NS/$DEPLOY has no autoscaler any more, so its replica count stays wherever somebody puts it." >&2
  echo "  It is meant to follow the load. Put a HorizontalPodAutoscaler back and make it work." >&2
  exit 1
fi
IFS='|' read -r NAME MIN MAX DESIRED CURRENT ACTIVE READING USED TARGET POD_TARGET LAST_SCALE <<EOF
$(printf '%s\n' "$AUTOSCALERS" | head -1)
EOF

ORIG_MIN="$(fault_state_get "$FAULT" min-replicas)"
if [ -n "$ORIG_MIN" ] && [ "$MIN" -gt "$ORIG_MIN" ]; then
  echo "FAIL: the autoscaler $NAME now keeps at least $MIN replicas, and it had a minimum of $ORIG_MIN." >&2
  echo "  A higher minimum adds pods whether or not there is load. Set minReplicas back to $ORIG_MIN." >&2
  exit 1
fi
if [ "$MAX" -le "${ORIG_MIN:-$MIN}" ]; then
  echo "FAIL: the autoscaler $NAME now keeps at most $MAX replicas, so it cannot add one when the load goes up." >&2
  echo "  Raise maxReplicas again." >&2
  exit 1
fi
if [ "$ACTIVE" != True ]; then
  echo "FAIL: the autoscaler $NAME cannot work out how many replicas $NS/$DEPLOY needs, so the count does not follow the load." >&2
  echo "  After a change to the app it needs up to a minute for a first reading." >&2
  hint
  exit 1
fi
if [ -z "$READING" ]; then
  echo "FAIL: the autoscaler $NAME does not read the CPU use of $NS/$DEPLOY." >&2
  echo "  It is meant to scale on CPU." >&2
  hint
  exit 1
fi

# The autoscaler adds a pod when the pods use more CPU than it aims for, by more
# than the 10% it ignores. inject.sh recorded what a pod used under the load, so
# an aim at that level or above never adds one, however the replica count got to
# where it is. The aim is a share of the CPU request, or of the limit when there
# is no request, unless the target is an amount of CPU itself.
DEMAND="$(fault_state_get "$FAULT" demand-millicores)"
if [ -n "$TARGET" ]; then
  CPU="$(kubectl -n "$NS" get deploy "$DEPLOY" \
    -o 'jsonpath={.spec.template.spec.containers[0].resources.requests.cpu}|{.spec.template.spec.containers[0].resources.limits.cpu}' 2>/dev/null || true)"
  REQUEST="${CPU%%|*}"
  REQUEST_M="$(cpu_millicores "${REQUEST:-${CPU##*|}}")"
  AIM=$((${REQUEST_M:-0} * TARGET / 100))
else
  AIM="$(cpu_millicores "$POD_TARGET")"
fi
if [ -n "$DEMAND" ] && [ $((${AIM:-0} * 11)) -ge $((DEMAND * 10)) ]; then
  echo "FAIL: the autoscaler $NAME aims for ${AIM}m of CPU a pod, and a pod of $NS/$DEPLOY used ${DEMAND}m when the traffic went up, so it adds none for this load." >&2
  echo "  Compare the CPU request, and the autoscaler's target, with what they were." >&2
  exit 1
fi

# With an aim it can act on, a last scale time is enough, and it stays after the
# load ends. Without one, the count can already be what the autoscaler wants
# because somebody scaled there first: then its own numbers must ask for more
# than the minimum, by more than the 10% it ignores.
SCALED=no
if [ -n "$LAST_SCALE" ]; then
  SCALED=yes
else
  case "$DESIRED|$CURRENT|$USED|$TARGET" in
    *[!0-9\|]* | \|* | *\|\|* | *\|) ;;
    *)
      if [ "$DESIRED" -gt "$MIN" ] && [ $((USED * CURRENT * 10)) -gt $((TARGET * MIN * 11)) ]; then SCALED=yes; fi
      ;;
  esac
fi
if [ "$SCALED" = no ]; then
  echo "FAIL: the autoscaler $NAME reads the CPU use of $NS/$DEPLOY (${USED:+$USED% of the request, }$READING a pod) and has not scaled it." >&2
  echo "  It acts within about a minute when use is above its target${TARGET:+ of $TARGET%}. If it stays below, compare the CPU request with what the app had." >&2
  echo "  The incident's traffic has to be running: labctl traffic start --app $DEPLOY --rps 120" >&2
  exit 1
fi
assert_workload_healthy "$NS" "$DEPLOY"
echo "OK: the autoscaler $NAME reads the CPU use of $NS/$DEPLOY and scales it, and every replica is ready."
