#!/bin/sh
# A caller without a mesh certificate gets no connection, while the mesh's own
# callers do get an answer.
set -eu
. "$(dirname "$0")/_callers.sh"

code=$(call id-shop checkout POST /charge) || exit 1
[ "$code" != 000 ] || fail "checkout, inside the mesh, gets no connection to payments either, so a refusal proves nothing." \
  "Is payments up? kubectl -n id-shop get pods"
code=$(call id-outside scanner GET /hostname) || exit 1
case "$code" in
  000) ;;
  403) fail "payments still takes scanner's plain-text connection, and only then refuses the request." \
    "Refuse the connection itself: a PeerAuthentication with mode STRICT (snippet 1)." ;;
  *) fail "scanner, which has no sidecar, reached payments in plain text and got $code." \
    "Require mutual TLS in id-shop: a PeerAuthentication with mode STRICT (snippet 1)." ;;
esac
echo "OK: payments takes connections with a mesh certificate only"
