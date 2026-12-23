#!/bin/sh
# The storefront may GET /orders and nothing else on the orders API. Cilium's
# proxy answers 403 to a request an http rule does not match.
set -eu
. "$(dirname "$0")/_policy.sh"

code=$(ask "$NS" storefront GET "$ORDERS/orders")
[ "$code" = 200 ] || fail "the storefront's GET /orders got $code instead of 200." \
  "Allow it out of the storefront and into orders on port 8080, method GET, path /orders(/.*)?"

for call in "DELETE /orders/1" "POST /orders" "GET /admin"; do
  code=$(ask "$NS" storefront "${call%% *}" "$ORDERS${call#* }")
  [ "$code" = 403 ] || fail "the storefront's $call got $code instead of 403." \
    "A rule on the port alone lets every method and path through. Add an http rule under toPorts on the policy that selects orders:" \
    "labctl scenario render cilium-network-policy manifests/storefront-reads-orders.yaml | kubectl apply -f -"
done
echo "OK: the storefront reads orders; DELETE, POST and other paths get 403"
