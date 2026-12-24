#!/bin/sh
# checkout reaches the payment provider at three addresses in a row, and still
# reaches its ledger in the cluster.
set -eu
. "$(dirname "$0")/../scripts/_provider.sh"
need_provider

code=$(call http://ledger:8080/hostname)
[ "$code" = 200 ] || fail "checkout's call to its ledger got $code instead of 200." \
  "The first egress rule drops everything no rule allows, calls inside the cluster and DNS too." \
  "What was dropped: Hubble with --namespace $NS --verdict DROPPED"

seen=""
for _turn in 1 2 3; do
  docker exec "$PROVIDER" /work/move </dev/null
  sleep 3
  ip=$(address_of api.payhub.example)
  code=$(call http://api.payhub.example:8080/hostname)
  [ "$code" = 200 ] || fail "after api.payhub.example moved to $ip, checkout got $code instead of 200." \
    "Allow the name, not an address: toFQDNs with matchName api.payhub.example, port 8080." \
    "toFQDNs only knows addresses it saw in an answer, so lookups to kube-dns need a rule with dns in it."
  seen="$seen $ip"
done
echo "OK: checkout reached api.payhub.example at$seen"
