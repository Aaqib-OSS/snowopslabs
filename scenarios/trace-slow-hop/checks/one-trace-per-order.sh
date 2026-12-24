#!/bin/sh
# One order is one trace, from checkout down to rates.
set -eu
. "$(dirname "$0")/../scripts/_trace.sh"

need_jaeger
hex() { od -An -N"$1" -tx1 /dev/urandom | tr -d ' \n'; }
id=$(hex 16)
order /order "00-$id-$(hex 8)-01" >/dev/null
missing=all
waited=0
# Sidecars send their spans every few seconds.
until [ -z "$missing" ] || [ "$waited" -ge 24 ]; do
  sleep 4
  waited=$((waited + 4))
  trace=$(jaeger "v3/traces/$id")
  missing=""
  for service in checkout cart pricing shipping tax rates; do
    case "$trace" in *"\"$service.$NS\""*) ;; *) missing="$missing $service" ;; esac
  done
done
[ "$missing" != " checkout cart pricing shipping tax rates" ] ||
  fail "Jaeger has no trace of an order sent just now." "Turn tracing on first: the check every-order-traced says how."
[ -z "$missing" ] || fail "the trace of an order lacks:$missing." \
  "A sidecar cannot know which incoming request an outgoing one belongs to. The service has to hand on the headers traceparent and tracestate." \
  "Compare what each service hands on: kubectl -n $NS get deploy -o custom-columns='NAME:.metadata.name,HANDS ON:.spec.template.spec.containers[0].env[?(@.name==\"HAND_ON_HEADERS\")].value'"
echo "OK: one order is one trace through all six services"
