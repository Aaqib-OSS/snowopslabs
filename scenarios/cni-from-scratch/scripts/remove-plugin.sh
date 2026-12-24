#!/bin/sh
# Takes the cluster back to no network plugin: removes the learner's Cilium and
# what it left on the nodes, and puts kube-proxy back. The nodes are kind's
# containers, so docker reaches them. Safe to run again.
set -eu

cluster="${CLUSTER_NAME:-snowops-kind}"

if helm status cilium -n kube-system >/dev/null 2>&1; then
  helm uninstall cilium -n kube-system --wait --timeout 3m >/dev/null
fi
kubectl get customresourcedefinitions -o name | grep '\.cilium\.io$' |
  xargs kubectl delete --ignore-not-found --timeout=60s >/dev/null 2>&1 || true

nodes=$(kubectl get nodes -o jsonpath='{range .items[*]}{.metadata.name}{"\n"}{end}')
for node in $nodes; do
  # Removing the pinned programs detaches them from the node's interfaces.
  # Cilium mounts the node's control groups under /var/run/cilium, and rm must
  # not go in there.
  docker exec "$node" sh -c '
    ! mountpoint -q /var/run/cilium/cgroupv2 || umount /var/run/cilium/cgroupv2
    rm -f /etc/cni/net.d/*cilium* /opt/cni/bin/cilium-cni
    rm -rf --one-file-system /sys/fs/bpf/cilium /sys/fs/bpf/tc/globals/cilium_* /var/run/cilium
    for link in cilium_vxlan cilium_host; do ip link del "$link" 2>/dev/null || true; done
    ip -o link show type veth | sed -n "s/^[0-9]*: \(lxc[^@:]*\).*/\1/p" | while read -r link; do ip link del "$link" || true; done
    iptables-save | grep -vi cilium | iptables-restore
  '
done

if ! kubectl -n kube-system get daemonset kube-proxy >/dev/null 2>&1; then
  docker exec "${cluster}-control-plane" kubeadm init phase addon kube-proxy \
    --config /kind/kubeadm.conf --kubeconfig /etc/kubernetes/admin.conf >/dev/null
fi

# Pods that held an address from the old plugin start over, and wait. Left
# running, their health probes go to addresses nobody has, out of the cluster.
kubectl get pods -A \
  -o jsonpath='{range .items[*]}{.metadata.namespace}{" "}{.metadata.name}{" host="}{.spec.hostNetwork}{"\n"}{end}' |
  while read -r ns pod host; do
    [ "$host" = host= ] || continue
    kubectl -n "$ns" delete pod "$pod" --wait=false --grace-period=0 --force >/dev/null 2>&1 </dev/null || true
  done

# A node reports the loss about a minute late, and the drill starts from
# nodes that are NotReady.
kubectl wait --for=condition=Ready=false nodes --all --timeout=180s >/dev/null
echo "Removed Cilium and put kube-proxy back: the cluster has no network plugin."
