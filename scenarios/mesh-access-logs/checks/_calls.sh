#!/bin/sh
# Shared by the mesh-access-logs check scripts; source it, do not run it.

NS=log-shop

# fail prints each argument on its own line to stderr and exits 1.
fail() {
  echo "FAIL: $1" >&2
  shift
  for line in "$@"; do
    echo "      $line" >&2
  done
  exit 1
}

# call <url> [container] prints the HTTP code storefront gets. Sent from the
# istio-proxy container a request leaves without the sidecar, in plain text. It
# stops when there is no pod to call from, because then nothing was tested.
call() {
  _code=$(kubectl -n "$NS" exec deploy/storefront -c "${2:-app}" -- \
    curl -s -m 10 -o /dev/null -w '%{http_code}' "$1" 2>/dev/null </dev/null) || true
  [ -n "$_code" ] || fail "no request could be sent from storefront, so nothing was tested." \
    "Look: kubectl -n $NS get pods"
  printf '%s' "$_code"
}

# flags <service> says how to read the reason from the sidecar's log.
flags() {
  echo "The code after the status in the sidecar's log says why: kubectl -n $NS logs deploy/storefront -c istio-proxy --tail=100 | grep '$1'"
}
