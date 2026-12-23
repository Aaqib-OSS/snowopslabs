#!/bin/sh
# Takes Multus's configuration and programs off the nodes, so the cluster's own
# network plugin is the only one again.
set -eu

for node in $(kubectl get nodes -o jsonpath='{.items[*].metadata.name}'); do
  docker exec "$node" sh -c 'rm -rf /etc/cni/net.d/*multus* /opt/cni/bin/multus* /opt/cni/bin/macvlan /opt/cni/bin/static'
done
echo "Removed Multus from the nodes."
