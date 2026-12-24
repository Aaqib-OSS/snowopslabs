#!/bin/sh
# Every node reports a working network, and the cluster's DNS runs on it.
set -eu
. "$(dirname "$0")/_net.sh"

waiting=$(kubectl get nodes \
  -o jsonpath='{range .items[*]}{.metadata.name}{" "}{.status.conditions[?(@.type=="Ready")].status}{" "}{.status.conditions[?(@.type=="Ready")].message}{"\n"}{end}' |
  awk 'NF && $2 != "True"')
[ -z "$waiting" ] || fail "these nodes are not Ready:" "$waiting" \
  "A network plugin puts its configuration in /etc/cni/net.d on every node. Install one: snippet 1"
dns=$(kubectl -n kube-system get deployment coredns -o jsonpath='{.status.readyReplicas}' 2>/dev/null) || dns=""
[ "${dns:-0}" -gt 0 ] || fail "the nodes are Ready, but CoreDNS is not." \
  "Look: kubectl -n kube-system get pods -l k8s-app=kube-dns"
echo "OK: every node is Ready and CoreDNS runs"
