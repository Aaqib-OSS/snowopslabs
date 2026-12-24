#!/bin/sh
# Names Jaeger as a tracing provider in the mesh configuration, takes out an
# earlier run's Telemetry, and waits for the shop. Nothing reports to the
# provider until a Telemetry resource names it.
set -eu
. "$(dirname "$0")/_trace.sh"

"$(dirname "$0")/unstage-tracing.sh" >/dev/null
kubectl -n "$NS" delete telemetries.telemetry.istio.io --all >/dev/null

mesh=$(kubectl -n istio-system get configmap istio -o yaml)
if echo "$mesh" | grep -q '^    extensionProviders:'; then
  # The list is there already: the new provider becomes its first item.
  after='^    extensionProviders:' list=''
else
  after='^  mesh: [|]' list='    extensionProviders: # trace-slow-hop\n'
fi
echo "$mesh" | awk -v after="$after" -v list="$list" -v ns="$NS" '
  { print }
  $0 ~ after && !done {
    printf list
    print "    - name: jaeger # trace-slow-hop"
    print "      opentelemetry: # trace-slow-hop"
    print "        service: jaeger." ns ".svc.cluster.local # trace-slow-hop"
    print "        port: 4317 # trace-slow-hop"
    done = 1
  }' | kubectl replace -f - >/dev/null
kubectl -n istio-system get configmap istio -o jsonpath='{.data.mesh}' | grep -q 'name: jaeger # trace-slow-hop' ||
  fail "the tracing provider was not added to the mesh configuration." "Look: kubectl -n istio-system get configmap istio -o yaml"

for deploy in jaeger checkout cart pricing tax rates shipping customers; do
  kubectl -n "$NS" rollout status "deployment/$deploy" --timeout=180s
done
# The first command of the drill reads what customers see, so a few orders have
# to be in by then.
waited=0
until [ "$(kubectl -n "$NS" logs deployment/customers 2>/dev/null | grep -c 'order -> 200')" -ge 3 ]; do
  [ "$waited" -lt 90 ] || fail "the shop takes no orders." "Look: kubectl -n $NS logs deployment/customers"
  sleep 3
  waited=$((waited + 3))
done
