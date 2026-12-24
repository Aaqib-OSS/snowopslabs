#!/bin/sh
# Customers outside reach web on one address out of the assigned range.
set -eu
. "$(dirname "$0")/../scripts/_outside.sh"
need_outside

ip=$(kubectl -n "$NS" get service web -o jsonpath='{.status.loadBalancer.ingress[0].ip}' 2>/dev/null) || ip=""
[ -n "$ip" ] || fail "web has no external address." \
  "It needs a Service of type LoadBalancer and a pool to take the address from: kubectl -n $NS get service web; kubectl get ciliumloadbalancerippools"
range=$(kubectl -n "$NS" get configmap callers -o jsonpath='{.data.customer-range}' 2>/dev/null) || range=""
# The range is a /28: the first three numbers match, and the last is one of 16.
echo "$ip $range" | awk -F'[./ ]' '{ exit !($1 == $5 && $2 == $6 && $3 == $7 && $4 >= $8 && $4 < $8 + 16) }' ||
  fail "web's address $ip is not in the customers' range $range." "Set that range in the CiliumLoadBalancerIPPool."

# A new customer each time: one that called before still remembers which node
# had the address.
got=$(docker run --rm --network "$NETWORK" --entrypoint curl \
  registry.k8s.io/e2e-test-images/agnhost:2.53 -s -m 5 "http://$ip/hostname" 2>/dev/null) || got=""
case "$got" in
  web-*) echo "OK: customers reach web on http://$ip" ;;
  *) fail "web has the address $ip, but a customer on that network gets '${got:-no answer}'." \
    "Having an address does not tell the network where it is. A CiliumL2AnnouncementPolicy makes one node answer for it." \
    "Which node holds it: kubectl -n kube-system get leases | grep l2announce" ;;
esac
