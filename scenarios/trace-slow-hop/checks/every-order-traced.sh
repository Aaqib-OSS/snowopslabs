#!/bin/sh
# Five orders make five traces. With the default of one request in a hundred
# most orders leave none.
set -eu
. "$(dirname "$0")/../scripts/_trace.sh"

need_jaeger
mark="probe-$$-$(date +%s)"
# The cluster's clock, which can be off from this machine's.
since=$(kubectl -n "$NS" exec deploy/customers -- date -u +%Y-%m-%dT%H:%M:%SZ 2>/dev/null </dev/null) ||
  fail "no order could be sent from the pod customers, so nothing was tested." "Look: kubectl -n $NS get pods"
for n in 1 2 3 4 5; do
  (order "/order/$mark-$n" >/dev/null) &
done
wait
found=0
waited=0
# Sidecars send their spans every few seconds.
until [ "$found" -eq 5 ] || [ "$waited" -ge 24 ]; do
  sleep 4
  waited=$((waited + 4))
  found=$(jaeger "v3/traces?query.service_name=checkout.$NS&query.num_traces=200&query.start_time_min=$since&query.start_time_max=2100-01-01T00:00:00Z" |
    grep -o "checkout:8080/order/$mark-[1-5]" | sort -u | grep -c . || true)
done
[ "$found" -gt 0 ] || fail "Jaeger has none of five orders sent just now." \
  "No sidecar reports anything until a Telemetry resource names a provider. The one for Jaeger is called jaeger." \
  "Without randomSamplingPercentage only one request in a hundred is traced."
[ "$found" -eq 5 ] || fail "Jaeger has $found of five orders sent just now." "Set randomSamplingPercentage to 100."
echo "OK: five orders, five traces"
