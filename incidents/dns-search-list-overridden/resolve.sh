#!/usr/bin/env bash
set -euo pipefail

NS="${TARGET_NAMESPACE:-go-api}"
DEPLOY="${TARGET_WORKLOAD:-go-api}"
FAULT="dns-search-list-overridden"
MARK="labfault-$FAULT"
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
LIB="$(cd "$SCRIPT_DIR/../_lib" && pwd)"
PROJECT_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"
# shellcheck source=incidents/_lib/state.sh
. "$LIB/state.sh"

RECORDED="$(fault_state_get "$FAULT" nameserver)"
ORIG_POLICY="$(fault_state_get "$FAULT" original-dns-policy)"
ORIG_CONFIG="$(fault_state_get "$FAULT" original-dns-config)"
ORIG_UPSTREAM="$(fault_state_get "$FAULT" original-upstream)"

# The Deployment's resolver settings and upstream go back to what they were,
# whatever a hand fix left: setting a value that is already right changes nothing.
if [ -z "$RECORDED" ]; then
  echo "No record of what the app was set to before - leaving its DNS settings and upstream in place."
  echo "  To use the cluster's own resolver again:"
  echo "    kubectl -n $NS patch deploy $DEPLOY --type=json -p '[{\"op\":\"add\",\"path\":\"/spec/template/spec/dnsPolicy\",\"value\":\"ClusterFirst\"},{\"op\":\"remove\",\"path\":\"/spec/template/spec/dnsConfig\"}]'"
else
  PATCH="{\"op\":\"add\",\"path\":\"/spec/template/spec/dnsPolicy\",\"value\":\"${ORIG_POLICY:-ClusterFirst}\"}"
  NOW_CONFIG="$(kubectl -n "$NS" get deploy "$DEPLOY" -o 'jsonpath={.spec.template.spec.dnsConfig}' 2>/dev/null || true)"
  if [ -n "$ORIG_CONFIG" ] && [ "$ORIG_CONFIG" != none ]; then
    PATCH="$PATCH,{\"op\":\"add\",\"path\":\"/spec/template/spec/dnsConfig\",\"value\":$ORIG_CONFIG}"
  elif [ -n "$NOW_CONFIG" ]; then
    PATCH="$PATCH,{\"op\":\"remove\",\"path\":\"/spec/template/spec/dnsConfig\"}"
  fi
  kubectl -n "$NS" patch "deploy/$DEPLOY" --type=json -p "[$PATCH]" >/dev/null 2>&1 || true
  if [ "$ORIG_UPSTREAM" = none ]; then
    kubectl -n "$NS" set env "deploy/$DEPLOY" UPSTREAM_URL- >/dev/null 2>&1 || true
  elif [ -n "$ORIG_UPSTREAM" ]; then
    kubectl -n "$NS" set env "deploy/$DEPLOY" "UPSTREAM_URL=$ORIG_UPSTREAM" >/dev/null 2>&1 || true
  fi
fi

fault_state_clear "$FAULT"
# Drop the labfault-* annotations an earlier drill may have left behind.
# shellcheck source=incidents/_lib/marks.sh
. "$LIB/marks.sh"
clear_marks "$NS" "$DEPLOY"

MON_NS="${MONITORING_NAMESPACE:-monitoring}"
kubectl delete prometheusrule "$MARK" labfault-silent -n "$MON_NS" --ignore-not-found 2>/dev/null || true

# inject.sh started the load that shows the errors, so resolve stops it. This
# also stops a run the user started themselves.
echo "Stopping the traffic generator this fault started..."
bash "$PROJECT_ROOT/src/services/traffic/stop.sh" >/dev/null 2>&1 || true

echo "Waiting for the rollout to complete..."
kubectl -n "$NS" rollout status "deploy/$DEPLOY" --timeout=120s || true
echo "Resolved."
