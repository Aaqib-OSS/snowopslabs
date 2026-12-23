#!/bin/sh
# Stops the node agent, then takes its chain off every node.
set -eu
. "$(dirname "$0")/_guard.sh"

kubectl -n node-guard delete daemonset node-guard --ignore-not-found --wait=true --timeout=60s
kubectl -n node-guard wait --for=delete pod -l app=node-guard --timeout=60s >/dev/null 2>&1 || true
for node in $(kubectl get nodes -o jsonpath='{.items[*].metadata.name}'); do
  docker exec "$node" sh -c "
    while iptables -w -D FORWARD -i eth0 -p tcp --dport $PORT -j $CHAIN 2>/dev/null; do :; done
    iptables -w -F $CHAIN 2>/dev/null
    iptables -w -X $CHAIN 2>/dev/null
    true"
done
echo "Removed the node agent's firewall rules."
