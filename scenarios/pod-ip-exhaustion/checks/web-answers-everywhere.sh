#!/bin/sh
# The client reaches a web pod on every worker by address, and the Service by
# its name.
set -eu
. "$(dirname "$0")/../scripts/_plugin.sh"

ask() { kubectl -n "$NS" exec deploy/client -- curl -s -m 5 "$1" 2>/dev/null </dev/null || true; }
one_each=$(kubectl -n "$NS" get pods -l app=web --field-selector status.phase=Running \
  -o jsonpath='{range .items[*]}{.metadata.name}{" "}{.status.podIP}{" "}{.spec.nodeName}{"\n"}{end}' | awk 'NF == 3 && !seen[$3]++')
[ "$(printf '%s\n' "$one_each" | grep -c .)" -ge 2 ] || fail "web does not run on both workers, so traffic between nodes cannot be tested." \
  "Look: kubectl -n $NS get pods -o wide"
while read -r pod ip node; do
  got=$(ask "http://$ip:8080/hostname")
  [ "$got" = "$pod" ] || fail "the client cannot reach $pod ($ip) on $node: ${got:-no answer}." \
    "The other nodes learn a new block from the CiliumNode. See what they route: kubectl -n kube-system exec ds/cilium -c cilium-agent -- cilium-dbg node list"
done <<PODS
$one_each
PODS
got=$(ask http://web.ip-lab.svc.cluster.local/hostname)
case "$got" in
  web-*) ;;
  *) fail "the client gets no answer from the Service by its name: ${got:-no answer}." \
    "Does CoreDNS run, with an address of the new range? kubectl -n kube-system get pods -l k8s-app=kube-dns -o wide" ;;
esac
echo "OK: the client reaches web on every worker, and by name"
