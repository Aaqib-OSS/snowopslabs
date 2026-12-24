#!/bin/sh
# shellcheck disable=SC2034  # read by the scripts that source this
# Shared by the kubernetes-network-policy scripts; source it, do not run it.
#
# Three containers stand outside the cluster, on the Docker network its nodes
# share. They are the bank: two servers in use and one it has retired.

SHOP=rules-shop
OPS=rules-ops
PARTNER=rules-partner
BANK="${CLUSTER_NAME:-snowops}-bank"

# fail prints each argument on its own line to stderr and exits 1.
fail() {
  echo "FAIL: $1" >&2
  shift
  for line in "$@"; do
    echo "      $line" >&2
  done
  exit 1
}

# told <key> prints one entry of the ConfigMap rules.
told() { kubectl -n "$SHOP" get configmap rules -o "jsonpath={.data.$1}" 2>/dev/null || true; }

# ask <namespace> <deployment> <host:port> prints the HTTP code that pod gets,
# 000 when nothing answers. It stops when there is no pod to call from, because
# then nothing was tested.
ask() {
  _code=$(kubectl -n "$1" exec "deploy/$2" -c app -- \
    curl -s -m 3 -o /dev/null -w '%{http_code}' "http://$3/hostname" 2>/dev/null </dev/null) || true
  [ -n "$_code" ] || fail "no request could be sent from $2 in $1, so nothing was tested." \
    "Look: kubectl -n $1 get pods"
  printf '%s' "$_code"
}

# allowed and refused <namespace> <deployment> <host:port> <hint...> stop the
# check when that call does the opposite.
allowed() {
  _call="$2 in $1 -> $3"
  _got=$(ask "$1" "$2" "$3") || exit 1
  shift 3
  [ "$_got" = 200 ] || fail "$_call should work and gets no answer ($_got)." "$@"
}
refused() {
  _call="$2 in $1 -> $3"
  _got=$(ask "$1" "$2" "$3") || exit 1
  shift 3
  [ "$_got" = 000 ] || fail "$_call should be refused and is answered ($_got)." "$@"
}
