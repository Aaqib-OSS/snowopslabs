#!/bin/sh
# checkout may look up only the names it needs. A lookup carries data too: the
# name itself reaches whoever runs the domain.
set -eu
. "$(dirname "$0")/../scripts/_provider.sh"

# lookup <name> prints the DNS status checkout gets, such as NOERROR.
lookup() {
  kubectl -n "$NS" exec deploy/checkout -- dig +tries=1 +time=3 +noall +comments "$1" 2>/dev/null </dev/null |
    sed -n 's/.*status: \([A-Z]*\).*/\1/p'
}

status=$(lookup api.payhub.example)
[ "$status" = NOERROR ] || fail "checkout's lookup of api.payhub.example answers '${status:-nothing}', so a refused one proves nothing." \
  "Allow lookups at kube-dns on port 53 for the names checkout needs."
status=$(lookup "card-4111.$(date +%s).tracker.example")
[ "$status" = REFUSED ] || [ -z "$status" ] || fail "checkout can send any text it likes to tracker.example inside a lookup (DNS answered $status)." \
  "List the names under rules.dns instead of matchPattern: \"*\"."
echo "OK: checkout looks up the names it needs, and others are refused"
