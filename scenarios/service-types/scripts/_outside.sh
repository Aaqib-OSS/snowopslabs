#!/bin/sh
# shellcheck disable=SC2034  # read by the scripts that source this
# Shared by the service-types scripts; source it, do not run it.
#
# One container stands outside the cluster, on the Docker network the kind
# nodes share. It runs the billing system, and it is where the stock scanner
# and the customers call from.

NS=svc-shop
CLUSTER="${CLUSTER_NAME:-snowops-kind}"
OUTSIDE="${CLUSTER}-outside"
NETWORK="${KIND_EXPERIMENTAL_DOCKER_NETWORK:-kind}"

# fail prints each argument on its own line to stderr and exits 1.
fail() {
  echo "FAIL: $1" >&2
  shift
  for line in "$@"; do
    echo "      $line" >&2
  done
  exit 1
}

# from_storefront and from_outside <url> print the body of one answer, nothing
# when there is none.
from_storefront() {
  kubectl -n "$NS" exec deploy/storefront -- curl -s -m 5 "$1" 2>/dev/null </dev/null || true
}
from_outside() {
  docker exec "$OUTSIDE" curl -s -m 5 "$1" 2>/dev/null </dev/null || true
}

# need_outside stops a check that has nowhere to call from.
need_outside() {
  docker exec "$OUTSIDE" true 2>/dev/null || fail "the container $OUTSIDE does not run, so nothing was tested." \
    "Start the drill again: labctl scenario up service-types --force"
}
