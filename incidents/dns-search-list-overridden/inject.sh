#!/usr/bin/env bash
set -euo pipefail

NS="${TARGET_NAMESPACE:-go-api}"
DEPLOY="${TARGET_WORKLOAD:-go-api}"
FAULT="dns-search-list-overridden"
# The dependency the app calls: echo-server, a prerequisite of this fault, by
# its short name. That form needs the cluster's search list to resolve.
UPSTREAM_NAMESPACE="${UPSTREAM_NAMESPACE:-echo-server}"
UPSTREAM_PORT="${UPSTREAM_PORT:-8080}"
UPSTREAM_HOST="echo-server.$UPSTREAM_NAMESPACE"
UPSTREAM="http://$UPSTREAM_HOST:$UPSTREAM_PORT/"
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
LIB="$(cd "$SCRIPT_DIR/../_lib" && pwd)"
PROJECT_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"
# shellcheck source=incidents/_lib/state.sh
. "$LIB/state.sh"
# shellcheck source=incidents/_lib/render.sh
. "$LIB/render.sh"
# shellcheck source=incidents/_lib/workload.sh
. "$LIB/workload.sh"

spec_value() {
  kubectl -n "$NS" get deploy "$DEPLOY" -o "jsonpath={.spec.template.spec.$1}" 2>/dev/null || true
}

# Without a record this is a first inject. With one, the originals it holds
# are kept: the Deployment now carries the fault's settings, not the lab's.
if [ -n "$(fault_state_get "$FAULT" nameserver)" ]; then
  if [ "$(spec_value dnsPolicy)" = None ]; then
    echo "Fault already injected - nothing to do."
    exit 0
  fi
  ORIG_POLICY="$(fault_state_get "$FAULT" original-dns-policy)"
  ORIG_CONFIG="$(fault_state_get "$FAULT" original-dns-config)"
  ORIG_UPSTREAM="$(fault_state_get "$FAULT" original-upstream)"
  NAMESERVER="$(fault_state_get "$FAULT" nameserver)"
else
  ORIG_POLICY="$(spec_value dnsPolicy)"
  ORIG_CONFIG="$(spec_value dnsConfig)"
  ORIG_UPSTREAM="$(kubectl -n "$NS" get deploy "$DEPLOY" \
    -o 'jsonpath={.spec.template.spec.containers[0].env[?(@.name=="UPSTREAM_URL")].value}' 2>/dev/null || true)"
  NAMESERVER="$(kubectl -n kube-system get svc kube-dns -o 'jsonpath={.spec.clusterIP}' 2>/dev/null || true)"
fi
ORIG_POLICY="${ORIG_POLICY:-ClusterFirst}"
ORIG_CONFIG="${ORIG_CONFIG:-none}"
ORIG_UPSTREAM="${ORIG_UPSTREAM:-none}"
if [ -z "$NAMESERVER" ]; then
  echo "ERROR: could not read the cluster DNS Service kube-dns in kube-system." >&2
  echo "  Check that it exists: kubectl -n kube-system get svc kube-dns" >&2
  exit 1
fi

# Arm the paging rule first so the on-call drill measures real detection.
# Tolerate a missing prometheus operator: the fault still works unpaged.
MON_NS="${MONITORING_NAMESPACE:-monitoring}"
render_rule "$SCRIPT_DIR/alerts/rule.yaml" | kubectl apply -n "$MON_NS" -f - >/dev/null 2>&1 ||
  echo "Note: the alert rule could not be installed (a lab without monitoring has none), so this incident does not page. The brief is your alert."

fault_state_save "$FAULT" "nameserver=$NAMESERVER" "original-dns-policy=$ORIG_POLICY" \
  "original-dns-config=$ORIG_CONFIG" "original-upstream=$ORIG_UPSTREAM" \
  "upstream=$UPSTREAM" "upstream-host=$UPSTREAM_HOST"

# Nothing printed here names the fault: the brief is fault.yaml's description
# and the page this armed.
echo "Rolling out this morning's release to $NS..."

# The app calls its upstream by the short name first, on the cluster's own
# resolver settings, where that name resolves.
kubectl -n "$NS" set env "deploy/$DEPLOY" "UPSTREAM_URL=$UPSTREAM" >/dev/null
# The change: the pod gets the cluster DNS server and a search list of only
# cluster.local, so "echo-server.echo-server" is tried as that name and as
# "echo-server.echo-server.cluster.local", and neither exists.
kubectl -n "$NS" patch "deploy/$DEPLOY" --type=json -p \
  "[{\"op\":\"add\",\"path\":\"/spec/template/spec/dnsPolicy\",\"value\":\"None\"},{\"op\":\"add\",\"path\":\"/spec/template/spec/dnsConfig\",\"value\":{\"nameservers\":[\"$NAMESERVER\"],\"searches\":[\"cluster.local\"],\"options\":[{\"name\":\"ndots\",\"value\":\"1\"}]}}]" >/dev/null
if ! kubectl -n "$NS" rollout status "deploy/$DEPLOY" --timeout=180s >/dev/null 2>&1; then
  echo "ERROR: $NS/$DEPLOY did not finish rolling out within 180s." >&2
  echo "  Check its pods: kubectl -n $NS get pods. Undoing the change..." >&2
  bash "$SCRIPT_DIR/resolve.sh" >/dev/null 2>&1 || true
  exit 1
fi

# An image older than UPSTREAM_URL ignores it: nothing would call the upstream
# and the fault would never take effect. Its /ready reports an upstream field.
SELECTOR="$(workload_selector "$NS" "$DEPLOY")"
POD_PORT="$(kubectl -n "$NS" get deploy "$DEPLOY" -o 'jsonpath={.spec.template.spec.containers[0].ports[0].containerPort}' 2>/dev/null || true)"
POD="$(running_pod "$NS" "$SELECTOR")"
if [ -n "$POD" ]; then
  case "$(pod_get "$NS" "$POD" "${POD_PORT:-8080}" /ready || true)" in
    *'"upstream"'*) ;;
    *)
      echo "ERROR: $NS/$DEPLOY does not call an upstream: its image predates UPSTREAM_URL." >&2
      echo "  Rebuild it, then inject again: labctl app build $DEPLOY && labctl app deploy $DEPLOY" >&2
      echo "Undoing the change..." >&2
      bash "$SCRIPT_DIR/resolve.sh" >/dev/null 2>&1 || true
      exit 1
      ;;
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
# FAULT_WAIT_SECONDS=0 skips the wait.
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
