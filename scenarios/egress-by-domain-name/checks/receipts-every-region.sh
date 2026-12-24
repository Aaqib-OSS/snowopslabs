#!/bin/sh
# checkout reaches the provider's receipt store in every region.
set -eu
. "$(dirname "$0")/../scripts/_provider.sh"
need_provider

for region in eu us; do
  name="$region.receipts.payhub.example"
  code=$(call "http://$name:8080/hostname")
  [ "$code" = 200 ] || fail "checkout's call to $name got $code instead of 200." \
    "One pattern covers all regions: *.receipts.payhub.example. The lookup and the connection each need it," \
    "under dns and under toFQDNs."
done
echo "OK: checkout reaches the receipt store in every region"
