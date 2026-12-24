#!/bin/sh
# Every CoreDNS pod sends corp.internal to the company's server: the answer is
# right, and that server saw a name made up for this check.
set -eu
. "$(dirname "$0")/_dns.sh"

name="check-$$-$(date +%s).corp.internal"
ips=$(dns_pods)
asked=0
for ip in $ips; do
  got=$(lookup "@$ip" ledger.corp.internal)
  [ "$got" = 10.99.0.10 ] || fail "the CoreDNS pod at $ip answers '${got:-nothing}' for ledger.corp.internal, not 10.99.0.10." \
    "Give CoreDNS a server block for corp.internal that forwards to the corp-dns Service: snippet 1" \
    "After a change it reloads within about a minute, or at once with: kubectl -n kube-system rollout restart deployment/coredns"
  lookup "@$ip" "$name" >/dev/null
  asked=$((asked + 1))
done
kubectl -n "$NS" logs deploy/corp-dns --tail=200 2>/dev/null | grep -q "$name" ||
  fail "ledger.corp.internal resolves, but the company's DNS server never saw a new name under corp.internal." \
    "Forward the zone instead of listing its names, or the next record they add is missing here."
echo "OK: all $asked CoreDNS pods forward corp.internal to the company's server"
