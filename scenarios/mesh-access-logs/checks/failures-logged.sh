#!/bin/sh
# storefront's sidecar logs a failed request, and leaves the good ones out.
set -eu
. "$(dirname "$0")/_calls.sh"

mark="check-$$-$(date +%s)"
code=$(call "http://catalog:8080/echo?msg=$mark-bad&code=500")
[ "$code" = 500 ] || fail "a request made to fail got $code instead of 500, so nothing was tested." "Look: kubectl -n $NS get pods"
code=$(call "http://catalog:8080/echo?msg=$mark-good")
[ "$code" = 200 ] || fail "catalog answered $code to a good request instead of 200, so nothing was tested."

# Envoy writes its log out every second or so; ten is generous.
tries=0
until logged=$(kubectl -n "$NS" logs deploy/storefront -c istio-proxy --since=60s 2>/dev/null | grep -F "$mark") &&
  printf '%s\n' "$logged" | grep -qF "$mark-bad"; do
  tries=$((tries + 1))
  [ "$tries" -lt 10 ] || fail "a request that failed with 500 is not in the log of storefront's sidecar." \
    "Turn access logs on for storefront with a Telemetry resource (snippet 1). It takes a few seconds to arrive."
  sleep 1
done
if printf '%s\n' "$logged" | grep -qF "$mark-good"; then
  fail "the sidecar logs the good requests too." \
    "On a busy service that is a line for every request. Keep the failures only: filter with response.code >= 500."
fi
echo "OK: storefront's sidecar logs failed requests, and only those"
