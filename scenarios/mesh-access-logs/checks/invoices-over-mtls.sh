#!/bin/sh
# storefront reaches invoices, and invoices still refuses plain text.
set -eu
. "$(dirname "$0")/_calls.sh"

code=$(call http://invoices:8080/hostname)
[ "$code" = 200 ] || fail "storefront's call to invoices got $code instead of 200." "$(flags invoices)" \
  "UC means the upstream closed the connection: it did not accept how the sidecar connected. Compare the DestinationRule's tls mode with the PeerAuthentication."
code=$(call http://invoices:8080/hostname istio-proxy)
[ "$code" = 000 ] || fail "invoices now takes plain text as well (HTTP $code)." \
  "Correct the caller's side, the DestinationRule, and leave mutual TLS required."
echo "OK: invoices answers over mutual TLS, and refuses plain text"
