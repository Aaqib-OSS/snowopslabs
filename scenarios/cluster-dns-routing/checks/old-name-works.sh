#!/bin/sh
# The app that still calls orders by its old name gets an answer from orders.
set -eu
. "$(dirname "$0")/_dns.sh"

got=$(in_pod billing curl -s -m 5 http://orders.shop.legacy/hostname)
case "$got" in
  orders-*) ;;
  *) fail "billing gets no answer from http://orders.shop.legacy/: ${got:-the name does not resolve}." \
    "Rewrite the old name to the Service's: rewrite name exact orders.shop.legacy orders.dns-lab.svc.cluster.local" ;;
esac
ip=$(kubectl -n "$NS" get service orders -o jsonpath='{.spec.clusterIP}')
got=$(lookup other.shop.legacy)
[ "$got" != "$ip" ] || fail "other.shop.legacy leads to orders too." "Rewrite the one name that moved, not everything under shop.legacy."
echo "OK: orders.shop.legacy reaches orders"
