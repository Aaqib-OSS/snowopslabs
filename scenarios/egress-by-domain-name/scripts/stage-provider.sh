#!/bin/sh
# Starts the provider outside the cluster and has the cluster's DNS ask it for
# its names. Safe to run again.
set -eu
. "$(dirname "$0")/_provider.sh"

kubectl -n "$NS" delete ciliumnetworkpolicies --all --ignore-not-found >/dev/null

# The provider's block is the last-but-one /24 of the nodes' own network.
# Docker hands out addresses from the other end.
subnet=$(docker network inspect "$NETWORK" -f '{{range .IPAM.Config}}{{println .Subnet}}{{end}}' | grep -v : | head -1)
[ -n "$subnet" ] || fail "the Docker network $NETWORK has no IPv4 subnet."
[ "${subnet#*/}" -le 22 ] || fail "the Docker network $NETWORK is $subnet, too small to give the provider a block of its own."
block=$(echo "$subnet" | awk -F'[./]' '{
  n = (($1 * 256 + $2) * 256 + $3) * 256 + $4 + 2 ^ (32 - $5) - 512
  printf "%d.%d.%d.", n / 16777216, (n / 65536) % 256, (n / 256) % 256 }')

docker rm -f "$PROVIDER" >/dev/null 2>&1 || true
docker create --name "$PROVIDER" --hostname provider --label "snowops.net/lab=$CLUSTER" \
  --network "$NETWORK" --restart unless-stopped --cap-add NET_ADMIN --entrypoint sh \
  registry.k8s.io/e2e-test-images/agnhost:2.53 /work/provider.sh "$block" >/dev/null
work=$(mktemp -d "${TMPDIR:-/tmp}/provider.XXXXXX")
trap 'rm -rf "$work"' EXIT
mkdir "$work/work"
cp "$(dirname "$0")/provider.sh" "$work/work/provider.sh"
docker cp -q "$work/work" "$PROVIDER:/work"
docker start "$PROVIDER" >/dev/null
dns=$(docker inspect -f "{{(index .NetworkSettings.Networks \"$NETWORK\").IPAddress}}" "$PROVIDER")
[ -n "$dns" ] || fail "the provider did not start." "Look: docker logs $PROVIDER"

corefile=$(kubectl -n kube-system get configmap coredns -o jsonpath='{.data.Corefile}')
[ -n "$corefile" ] || fail "configmap/coredns in kube-system holds no Corefile, so this cluster's DNS is not the CoreDNS this drill edits."
{
  printf '%s\n' "$corefile" | without_zone
  cat <<CONF
# egress-by-domain-name: start
payhub.example:53 tracker.example:53 {
    errors
    forward . $dns
}
# egress-by-domain-name: end
CONF
} | write_corefile

for deploy in ledger checkout; do
  kubectl -n "$NS" rollout status "deployment/$deploy" --timeout=180s
done
echo "The provider and the tracker answer from ${block}0/24, and their names move every 20 seconds."
