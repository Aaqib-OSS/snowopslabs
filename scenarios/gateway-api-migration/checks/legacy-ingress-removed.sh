#!/bin/sh
# Grades the end of the migration: no Ingress is left in the shop namespace.
# Failing to read the namespace fails the check, because an unanswered question
# is not an empty namespace. The cut-over check is what proves the Gateway took
# the traffic before the Ingress went.
set -eu
. "$(dirname "$0")/_gateway.sh"

left=$(kubectl -n "$NS" get ingress -o name 2>/dev/null) ||
  fail "the Ingresses in namespace $NS could not be read." "kubectl -n $NS get ingress"

[ -z "$left" ] || fail "the old Ingress is still there: $(printf '%s' "$left" | tr '\n' ' ')." \
  "Remove it once the Gateway carries the traffic: kubectl -n $NS delete ingress shop"

echo "OK: no Ingress is left in $NS; the Gateway is the only way in."
