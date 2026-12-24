#!/bin/sh
# The learner's way through the five callers, for the cluster suite.
set -eu
. "$PROJECT_ROOT/src/test/cluster/solve-lib.sh"
ns=svc-shop

told() { kubectl -n "$ns" get configmap callers -o "jsonpath={.data.$1}"; }
kubectl -n "$ns" expose deployment catalog --port=80 --target-port=8080
for file in search stock web billing; do
  render service-types "manifests/$file.yaml" |
    sed "s#<customer-range>#$(told customer-range)#; s#<billing-ip>#$(told billing-ip)#" | kubectl apply -f -
done
answered() {
  ip=$(kubectl -n "$ns" get service web -o 'jsonpath={.status.loadBalancer.ingress[0].ip}')
  [ -n "$ip" ] && docker exec "$(told outside-container)" curl -s -m 3 "http://$ip/hostname" | grep -q '^web-'
}
wait_until 90 "a customer reaching web" answered
