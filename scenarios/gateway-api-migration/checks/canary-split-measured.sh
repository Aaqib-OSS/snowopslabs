#!/bin/sh
# Grades the weighted split by measuring it: 200 requests through the Gateway,
# counted by the version each one reached. An 80/20 split puts about 40 on v2;
# 20 to 60 leaves room for chance (more than three standard deviations each way)
# and still rejects a 100/0 route, a 50/50 route and a route to v2 alone.
set -eu
. "$(dirname "$0")/_gateway.sh"

N=200
LOW=20
HIGH=60
MIN_OK=190

need_gateway_ip

script=$(
  cat <<EOF
i=0
while [ \$i -lt $N ]; do
  v=\$(curl -s -m 3 -H 'Host: $HOST' 'http://$IP/shop/version' | sed -n 's/.*"version": *"\([^"]*\)".*/\1/p')
  echo "ver=\${v:-none}"
  i=\$((i + 1))
done
EOF
)
# Answers logged before a timeout still count, so a slow route reads as
# requests that did not arrive rather than as a pod that never ran.
out=$(probe "$script") || true

count() { printf '%s\n' "$out" | grep -c "^ver=$1\$" || true; }
v1=$(count v1)
v2=$(count v2)
none=$(count none)
ok=$((v1 + v2))

[ $((ok + none)) -gt 0 ] || fail "the probe pod gave no answers, so the split could not be measured." \
  "Check the cluster can run a pod and pull $PROBE_IMAGE: kubectl -n $NS get events --sort-by=.lastTimestamp | tail"

[ "$ok" -ge "$MIN_OK" ] || fail "only $ok of $N requests reached v1 or v2 ($none failed)." \
  "The route has to serve while it splits: kubectl -n $NS describe httproute"

if [ "$v2" -lt "$LOW" ] || [ "$v2" -gt "$HIGH" ]; then
  fail "v2 served $v2 of $N requests (v1 served $v1); an 80/20 split puts $LOW to $HIGH on v2." \
    "Give shop-v1 weight 80 and shop-v2 weight 20 on the route's backendRefs: labctl scenario render gateway-api-migration manifests/canary-route.yaml | kubectl apply -f -"
fi

echo "OK: v1 served $v1 and v2 served $v2 of $N requests, inside the 80/20 band of $LOW to $HIGH on v2."
