#!/bin/sh
# kube-proxy and its rules are gone from every node, and a ClusterIP and a
# NodePort still answer, so Cilium is what serves them.
set -eu
. "$(dirname "$0")/_net.sh"

if kubectl -n kube-system get daemonset kube-proxy >/dev/null 2>&1; then
  fail "kube-proxy still runs." \
    "With kubeProxyReplacement on, Cilium answers for Services: kubectl -n kube-system delete daemonset,configmap kube-proxy"
fi
agents=$(kubectl -n kube-system get pods -l k8s-app=cilium \
  -o jsonpath='{range .items[*]}{.metadata.name}{" "}{.spec.nodeName}{"\n"}{end}' 2>/dev/null) || agents=""
[ -n "$agents" ] || fail "no Cilium agent runs." "Look: kubectl -n kube-system get pods -l k8s-app=cilium"
printf '%s\n' "$agents" | while read -r pod node; do
  rules=$(kubectl -n kube-system exec "$pod" -c cilium-agent -- iptables-save 2>/dev/null </dev/null) ||
    fail "could not read the iptables rules of $node."
  left=$(printf '%s\n' "$rules" | grep -c -- '-A KUBE-SVC-' || true)
  [ "$left" -eq 0 ] || fail "$node still has $left of kube-proxy's Service rules." \
    "They outlive the DaemonSet and point at pods that move on. Clean them on every node: command 7"
done

ip=$(kubectl -n "$NS" get service web -o jsonpath='{.spec.clusterIP}')
case "$(from_client "http://$ip/hostname")" in
  web-*) ;;
  *) fail "the Service's cluster IP $ip does not answer without kube-proxy." \
    "Is the replacement on? kubectl -n kube-system exec ds/cilium -c cilium-agent -- cilium-dbg status | grep KubeProxyReplacement" ;;
esac
node_ip=$(kubectl get nodes -l node-role.kubernetes.io/control-plane -o jsonpath='{.items[0].status.addresses[?(@.type=="InternalIP")].address}')
case "$(from_client "http://$node_ip:30060/hostname")" in
  web-*) ;;
  *) fail "node port 30060 on $node_ip does not answer." ;;
esac
echo "OK: no kube-proxy, no rules of its left, and Services answer on their cluster IP and node port"
