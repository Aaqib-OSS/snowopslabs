#!/bin/sh
# Waits until Multus is the first network configuration on every node, so a pod
# the learner annotates is not started without it.
set -eu

kubectl -n kube-system rollout status daemonset/kube-multus-ds --timeout=240s
for node in $(kubectl get nodes -o jsonpath='{.items[*].metadata.name}'); do
  waited=0
  until docker exec "$node" sh -c 'ls /etc/cni/net.d | head -1 | grep -q multus && [ -x /opt/cni/bin/macvlan ]'; do
    [ "$waited" -lt 60 ] || {
      echo "Multus did not write its configuration on $node." >&2
      exit 1
    }
    sleep 2
    waited=$((waited + 2))
  done
done
echo "Multus is ready on every node."
