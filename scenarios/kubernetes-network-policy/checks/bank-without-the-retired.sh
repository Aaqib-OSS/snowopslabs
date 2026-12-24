#!/bin/sh
# api reaches every server of the bank but the retired one, and web none.
set -eu
. "$(dirname "$0")/../scripts/_rules.sh"

retired=$(told retired-ip)
servers=$(told bank-servers)
[ -n "$retired" ] && [ -n "$servers" ] || fail "the ConfigMap rules does not say where the bank is, so nothing was tested." \
  "Start the drill again: labctl scenario up kubernetes-network-policy --force"
docker exec "$BANK-1" curl -s -m 5 -o /dev/null "http://$retired:8443/hostname" 2>/dev/null </dev/null ||
  fail "the bank's servers do not answer each other, so nothing was tested." \
    "Start the drill again: labctl scenario up kubernetes-network-policy --force"

for ip in $servers; do
  allowed "$SHOP" api "$ip:8443" "The bank is outside the cluster: allow its network with an ipBlock, port 8443, in Egress for app: api."
done
refused "$SHOP" api "$retired:8443" "Take the retired server out of the block with except."
refused "$SHOP" web "${servers%% *}:8443" "Only api calls the bank."
echo "OK: api reaches the bank's servers, not the retired one, and web reaches none"
