#!/bin/sh
# A device outside the cluster reaches stock on port 30080 of every node.
set -eu
. "$(dirname "$0")/../scripts/_outside.sh"
need_outside

nodes=$(kubectl get nodes -o jsonpath='{range .items[*]}{.metadata.name}{" "}{.status.addresses[?(@.type=="InternalIP")].address}{"\n"}{end}' | awk '{print $1 " " $2}')
[ -n "$nodes" ] || fail "the cluster lists no nodes, so nothing was tested."
while read -r name ip; do
  got=$(from_outside "http://$ip:30080/hostname")
  case "$got" in
    stock-*) ;;
    "") fail "the scanner gets no answer on $ip:30080 (node $name)." \
      "The scanner's port is fixed, so the Service has to name it: type NodePort, nodePort: 30080, targetPort 8080." \
      "Look: kubectl -n $NS get service stock" ;;
    *) fail "port 30080 on node $name is answered by $got, not by stock." "Look at the Service's selector." ;;
  esac
done <<NODES
$nodes
NODES
echo "OK: the scanner reaches stock on port 30080 of every node"
