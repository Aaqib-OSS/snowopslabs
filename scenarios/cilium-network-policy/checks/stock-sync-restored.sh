#!/bin/sh
# stock-sync has its feed on port 9090 back, and only that: it stays off the
# orders API, and the storefront stays off the feed.
set -eu
. "$(dirname "$0")/_policy.sh"

code=$(ask "$NS" stock-sync GET "$STOCK/stock")
[ "$code" = 200 ] || fail "stock-sync's request to the stock feed got $code instead of 200." \
  "Read the drop it leaves in Hubble (--namespace $NS --verdict DROPPED): who calls whom, on which port?" \
  "Then allow exactly that, out of stock-sync and into orders."

code=$(ask "$NS" storefront GET "$STOCK/stock")
[ "$code" = 000 ] || fail "the storefront can reach the stock feed too (HTTP $code)." \
  "Allow port 9090 from stock-sync only, not from every pod in the namespace."

code=$(ask "$NS" stock-sync GET "$ORDERS/orders")
[ "$code" = 000 ] || [ "$code" = 403 ] || fail "stock-sync can call the orders API as well (HTTP $code)." \
  "It needs port 9090 only."
echo "OK: stock-sync reads its feed on 9090 and nothing more; the storefront cannot"
