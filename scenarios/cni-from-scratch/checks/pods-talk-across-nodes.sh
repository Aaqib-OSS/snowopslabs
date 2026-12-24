#!/bin/sh
# The client reaches web's pod on each worker by address, and the Service by
# its DNS name.
set -eu
. "$(dirname "$0")/_net.sh"

pods=$(kubectl -n "$NS" get pods -l app=web --field-selector status.phase=Running \
  -o jsonpath='{range .items[*]}{.metadata.name}{" "}{.status.podIP}{" "}{.spec.nodeName}{"\n"}{end}')
nodes=$(printf '%s\n' "$pods" | awk 'NF == 3 { print $3 }' | sort -u | grep -c . || true)
[ "$nodes" -ge 2 ] || fail "web runs on $nodes node(s), so traffic between nodes cannot be tested." \
  "It needs both workers: kubectl -n $NS get pods -o wide"
printf '%s\n' "$pods" | while read -r pod ip node; do
  got=$(from_client "http://$ip:8080/hostname" </dev/null)
  [ "$got" = "$pod" ] || fail "the client cannot reach $pod ($ip) on $node: ${got:-no answer}." \
    "Pods on one node reach each other without a tunnel. Between nodes the traffic goes through Cilium's: kubectl -n kube-system exec ds/cilium -c cilium-agent -- cilium-dbg status --verbose"
done
got=$(from_client http://web.net-lab.svc.cluster.local/hostname)
case "$got" in
  web-*) ;;
  *) fail "the client gets no answer from the Service by its name: ${got:-no answer}." \
    "Does the name resolve? kubectl -n $NS exec deploy/client -- dig +short web.net-lab.svc.cluster.local" ;;
esac
echo "OK: the client reaches web on both workers, and by name"
