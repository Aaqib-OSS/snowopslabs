#!/bin/sh
# The exporter's resolver asks for a full name as it stands, and short Service
# names still work for it.
set -eu
. "$(dirname "$0")/_dns.sh"

conf=$(in_pod exporter cat /etc/resolv.conf)
[ -n "$conf" ] || fail "the exporter's pod did not answer." "Look: kubectl -n $NS get pods -l app=exporter"
ndots=$(printf '%s\n' "$conf" | sed -n 's/.*ndots:\([0-9]*\).*/\1/p' | tail -1)
[ "${ndots:-1}" -le 2 ] || fail "the exporter's resolver has ndots:$ndots, so hr.corp.internal is tried under every search domain first." \
  "Set it for this app in the pod template's dnsConfig: snippet 2"
got=$(in_pod exporter curl -s -m 5 http://orders/hostname)
case "$got" in
  orders-*) ;;
  *) fail "the exporter no longer reaches http://orders/ by its short name: ${got:-no answer}." \
    "Keep dnsPolicy: ClusterFirst, which writes the search domains, and change only ndots." ;;
esac
echo "OK: the exporter's resolver has ndots:${ndots:-1} and still finds Services by short name"
