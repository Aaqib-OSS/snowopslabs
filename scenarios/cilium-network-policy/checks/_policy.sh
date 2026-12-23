#!/bin/sh
# shellcheck disable=SC2034  # read by the scripts that source this
# Shared by the cilium-network-policy check scripts; source it, do not run it.
#
# Each check sends requests from the pods the policies are about. curl prints
# 000 for a connection that was dropped, and nothing when it could not run at
# all, so a lab that cannot answer never reads as a refusal.

NS=np-shop
OTHER=np-other
ORDERS=http://orders.np-shop:8080
STOCK=http://orders.np-shop:9090

# fail prints each argument on its own line to stderr and exits 1.
fail() {
  echo "FAIL: $1" >&2
  shift
  for line in "$@"; do
    echo "      $line" >&2
  done
  exit 1
}

# ask <namespace> <deployment> <method> <url> prints the HTTP status one request
# from that workload's client container gets.
ask() {
  _code=$(kubectl -n "$1" exec "deploy/$2" -c client -- \
    curl -s -m 3 -o /dev/null -w '%{http_code}' -X "$3" "$4" 2>/dev/null) || true
  [ -n "$_code" ] || fail "could not send a request from $2 in $1, so nothing was tested." \
    "See whether its pod runs: kubectl -n $1 get pods"
  echo "$_code"
}
