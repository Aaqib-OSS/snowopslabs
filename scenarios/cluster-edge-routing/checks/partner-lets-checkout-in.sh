#!/bin/sh
# checkout reaches the partner from the address it allows, while it runs on
# another node, and no other pod's traffic takes that way out.
set -eu
. "$(dirname "$0")/../scripts/_edge.sh"

brief() {
  kubectl -n "$NS" get configmap network-brief -o "jsonpath={.data.$1}" 2>/dev/null || true
}
url=$(brief partner-url)
allowed=$(brief partner-allows)
if [ -z "$url" ] || [ -z "$allowed" ]; then
  fail "the network brief is missing, so the partner's address is not known." \
    "Start the drill again: labctl scenario up cluster-edge-routing --force"
fi

host=$(kubectl -n "$NS" get pod -l app=checkout -o jsonpath='{.items[0].status.hostIP}' 2>/dev/null) || host=""
[ -n "$host" ] || fail "checkout has no running pod." "Look: kubectl -n $NS get pods"
[ "$host" != "$allowed" ] || fail "checkout runs on the node the partner allows, so it gets in without a gateway." \
  "The next time it is scheduled elsewhere it is locked out. Put its nodeSelector back and route its traffic instead."

answer=$(kubectl -n "$NS" exec deploy/checkout -- curl -s -m 5 "$url" 2>/dev/null) || answer=""
case "$answer" in
  "welcome $allowed"*) ;;
  "") fail "the partner gave checkout no answer." \
    "Is a node labelled as the way out? kubectl get nodes -L snowops.net/egress" \
    "A gateway policy that matches no node drops the traffic. See what the agents hold: kubectl -n kube-system exec ds/cilium -c cilium-agent -- cilium-dbg bpf egress list" ;;
  *) fail "the partner refused checkout: $answer" \
    "It allows $allowed only. Label that node as the way out and send checkout's traffic to the partner through it: labctl scenario render cluster-edge-routing manifests/egress-gateway.yaml" ;;
esac

answer=$(kubectl -n "$NS" exec deploy/catalog -- curl -s -m 5 "$url" 2>/dev/null) || answer=""
case "$answer" in
  *"not on the allow list"*) ;;
  welcome*) fail "catalog gets in at the partner too." "Select checkout's label in the policy, not every pod in $NS." ;;
  *) fail "catalog's own request to the partner got no answer, so the policy's reach is not known." ;;
esac
echo "OK: the partner sees checkout as $allowed, from a pod on $host, and still refuses catalog"
