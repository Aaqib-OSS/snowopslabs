#!/usr/bin/env bash
# Passes (exit 0) when the app survives the database being down: the
# maintenance block is still in place, the app still uses the database, its
# liveness probe answers on a pod without it, no container has restarted in
# the last two minutes, every replica is ready and /version answers through the
# Service.
#
# It grades the outcome, so a liveness probe on a shallow path and the database
# check switched off both pass. Removing the policy, taking the database away,
# deleting the probe and restarting the pods all leave the app depending on a
# database it cannot reach, or the lab without its outage, and fail.
set -euo pipefail
NS="${TARGET_NAMESPACE:-go-api}"
DEPLOY="${TARGET_WORKLOAD:-go-api}"
FAULT="liveness-checks-dependency"
RECENT_SECONDS=120

LIB="$(cd "$(dirname "$0")/../../_lib" && pwd)"
# shellcheck source=/dev/null
. "$LIB/assert.sh"
# shellcheck source=/dev/null
. "$LIB/state.sh"
# shellcheck source=/dev/null
. "$LIB/workload.sh"

POLICY="$(fault_state_get "$FAULT" policy)"
POLICY="${POLICY:-db-maintenance-window}"
PG_NS="${POSTGRES_NAMESPACE:-postgres}"

assert_scaled_up "$NS" "$DEPLOY"

probe_get() {
  kubectl -n "$NS" get deploy "$DEPLOY" \
    -o "jsonpath={.spec.template.spec.containers[0].livenessProbe$1}" 2>/dev/null || true
}

# get_raw <path> - print the body of an API-server proxied GET, failing unless
# the answer is 2xx. A hung request is cut off instead of using up the check.
get_raw() {
  kubectl get --raw "$1" --request-timeout=15s 2>/dev/null
}

HAS_DB="$(kubectl -n "$NS" get deploy "$DEPLOY" \
  -o 'jsonpath={.spec.template.spec.containers[0].env[?(@.name=="DATABASE_URL")].name}' 2>/dev/null || true)"
if [ -z "$HAS_DB" ]; then
  echo "FAIL: $NS/$DEPLOY no longer has a DATABASE_URL, so it does not use the database." >&2
  echo "  The app needs its database. It has to stay up while the database is away, not drop it." >&2
  exit 1
fi

if ! kubectl -n "$PG_NS" get networkpolicy "$POLICY" >/dev/null 2>&1; then
  echo "FAIL: the NetworkPolicy $POLICY is gone from $PG_NS, so the database is reachable again." >&2
  echo "  The window is announced: the database is down for maintenance; the app must survive it. Leave the window and fix the app." >&2
  exit 1
fi

if [ -z "$(probe_get "")" ]; then
  echo "FAIL: $NS/$DEPLOY has no liveness probe, so a hung process would never be restarted." >&2
  echo "  The restarts stopped because nothing checks the app any more. Put a probe back that does not need the database." >&2
  exit 1
fi

SELECTOR="$(workload_selector "$NS" "$DEPLOY")"
POD="$(running_pod "$NS" "$SELECTOR")"
if [ -z "$POD" ]; then
  echo "FAIL: no pod of $NS/$DEPLOY is running to try the liveness probe on." >&2
  exit 1
fi

# The probe's own path is asked on a pod, as the kubelet asks it. A path that
# needs the database fails here while the window is open.
PROBE_PATH="$(probe_get .httpGet.path)"
if [ -n "$PROBE_PATH" ]; then
  PORT="$(container_port "$NS" "$DEPLOY" "$(probe_get .httpGet.port)")"
  SCHEME="$(probe_get .httpGet.scheme)"
  if [ -z "$PORT" ]; then
    echo "FAIL: the liveness probe of $NS/$DEPLOY names a port the container does not declare." >&2
    exit 1
  fi
  TARGET="$POD:$PORT"
  [ "${SCHEME:-HTTP}" != HTTPS ] || TARGET="https:$TARGET"
  if ! get_raw "/api/v1/namespaces/$NS/pods/$TARGET/proxy$PROBE_PATH" >/dev/null; then
    echo "FAIL: the liveness probe of $NS/$DEPLOY (GET $PROBE_PATH on port $PORT) fails on $POD while the database is down." >&2
    echo "  A failing liveness probe restarts the container. Stuck? '${LAB_HINT_COMMAND:-labctl incident hint}' walks you in.${LAB_HINT_COST:+ Each hint costs ${LAB_HINT_COST}% of the score.}" >&2
    exit 1
  fi
fi

# A window that is not really open proves nothing: with the database
# reachable, "/" answers through it.
APP_PORT="$(kubectl -n "$NS" get deploy "$DEPLOY" -o 'jsonpath={.spec.template.spec.containers[0].ports[0].containerPort}' 2>/dev/null || true)"
BODY="$(get_raw "/api/v1/namespaces/$NS/pods/$POD:${APP_PORT:-8080}/proxy/" || true)"
case "$BODY" in
  *'"database":"ok"'*)
    echo "FAIL: $POD reaches the database, so the maintenance window is not in effect." >&2
    echo "  The window is announced: the database is down for maintenance; the app must survive it. Restore the policy $POLICY." >&2
    exit 1
    ;;
esac

# A container killed in the last two minutes means the app does not survive the
# window, whatever the probe says now. Times are read as UTC and compared in awk,
# which keeps this independent of the date command's flags.
NOW="${CHECK_NOW_EPOCH:-$(date +%s)}"
ROWS="$(kubectl -n "$NS" get pods -l "$SELECTOR" \
  -o 'jsonpath={range .items[*]}{.metadata.name}|{.metadata.deletionTimestamp}|{.status.containerStatuses[*].lastState.terminated.finishedAt}{"\n"}{end}' 2>/dev/null || true)"
RECENT="$(printf '%s\n' "$ROWS" | awk -F'|' -v now="$NOW" -v window="$RECENT_SECONDS" '
  function epoch(ts,   a, y, m, d, era, yoe, doy, doe) {
    split(ts, a, /[-T:Z]/)
    y = a[1] + 0; m = a[2] + 0; d = a[3] + 0
    if (m <= 2) y--
    era = int(y / 400)
    yoe = y - era * 400
    doy = int((153 * (m + (m > 2 ? -3 : 9)) + 2) / 5) + d - 1
    doe = yoe * 365 + int(yoe / 4) - int(yoe / 100) + doy
    return (era * 146097 + doe - 719468) * 86400 + a[4] * 3600 + a[5] * 60 + a[6]
  }
  NF >= 3 && $2 == "" {
    n = split($3, times, " ")
    for (i = 1; i <= n; i++) {
      age = now - epoch(times[i])
      if (age >= 0 && age < window) { printf "%s (%ds ago) ", $1, age; break }
    }
  }')"
if [ -n "$RECENT" ]; then
  echo "FAIL: a container of $NS/$DEPLOY was killed in the last ${RECENT_SECONDS}s: $RECENT" >&2
  echo "  The app is still restarting. Read the pod's last state and events for what keeps killing it." >&2
  exit 1
fi

assert_workload_healthy "$NS" "$DEPLOY"

# A page that never uses the database answers through the Service, as a user's
# request would.
SVC_PORT="$(kubectl -n "$NS" get svc "$DEPLOY" -o 'jsonpath={.spec.ports[0].port}' 2>/dev/null || true)"
if ! get_raw "/api/v1/namespaces/$NS/services/$DEPLOY:${SVC_PORT:-8080}/proxy/version" >/dev/null; then
  echo "FAIL: GET /version through the Service $NS/$DEPLOY does not answer." >&2
  echo "  /version never touches the database, so it should work during the window. Does the Service have ready endpoints?" >&2
  exit 1
fi
echo "OK: $NS/$DEPLOY serves /version through its Service with the database down, and nothing restarted in the last ${RECENT_SECONDS}s."
