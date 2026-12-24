#!/bin/sh
# checkout reaches coupons on the port it calls, and coupons still refuses
# everybody else.
set -eu
. "$(dirname "$0")/../scripts/_nodes.sh"

# call <deployment> prints the HTTP code that workload gets from coupons.
call() {
  _code=$(kubectl -n "$NS" exec "deploy/$1" -- curl -s -m 3 -o /dev/null -w '%{http_code}' http://coupons:8080/hostname 2>/dev/null </dev/null) || true
  [ -n "$_code" ] || fail "no request could be sent from $1, so nothing was tested." "Look: kubectl -n $NS get pods"
  printf '%s' "$_code"
}
code=$(call checkout)
[ "$code" = 200 ] || fail "checkout's call to coupons got $code instead of 200." \
  "The drop metric names the reason and both ends. Then compare the port checkout calls with the one the policy allows:" \
  "kubectl -n $NS get ciliumnetworkpolicy coupons-callers -o yaml"
code=$(call stock)
[ "$code" = 000 ] || fail "stock can call coupons as well (HTTP $code)." \
  "Correct the port in coupons-callers instead of deleting the policy or opening it to everyone."
echo "OK: checkout reaches coupons, and nobody else does"
