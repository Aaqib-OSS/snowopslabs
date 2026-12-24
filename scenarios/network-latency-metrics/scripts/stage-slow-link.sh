#!/bin/sh
# Slows the link of the second worker by 80 ms and puts stock on it. Safe to
# run again: it takes out an earlier run's answers first.
set -eu
. "$(dirname "$0")/_nodes.sh"

mend_nodes
good=$(workers | sed -n 1p)
bad=$(workers | sed -n 2p)
[ -n "$bad" ] || fail "this drill needs two worker nodes: one of them gets a slow link." \
  "Set AGENTS=2 in .env, then: labctl reset --rebuild"

# CoreDNS runs off the slow node, so that only stock's own path is slow and
# moving stock is enough to make checkout fast.
dns_on=$(kubectl -n kube-system get pods -l k8s-app=kube-dns -o jsonpath='{range .items[*]}{.spec.nodeName}{"\n"}{end}')
if printf '%s\n' "$dns_on" | grep -qx "$bad"; then
  kubectl cordon "$bad" >/dev/null
  kubectl -n kube-system rollout restart deployment/coredns >/dev/null
  kubectl -n kube-system rollout status deployment/coredns --timeout=180s
  kubectl uncordon "$bad" >/dev/null
fi

kubectl -n "$NS" delete prometheusrules --all >/dev/null
kubectl -n "$NS" delete ciliumnetworkpolicies watch-what-checkout-sends watch-what-arrives --ignore-not-found >/dev/null

# prefer <deployment> <node> starts it there. A preference, not a rule: once
# the node is cordoned, the next pod goes elsewhere.
prefer() {
  kubectl -n "$NS" patch deployment "$1" --type merge -p "{\"spec\":{\"template\":{\"spec\":{\"affinity\":{\"nodeAffinity\":{
    \"preferredDuringSchedulingIgnoredDuringExecution\":[{\"weight\":100,\"preference\":{\"matchExpressions\":[
      {\"key\":\"kubernetes.io/hostname\",\"operator\":\"In\",\"values\":[\"$2\"]}]}}]}}}}}}" >/dev/null
}
prefer checkout "$good"
prefer coupons "$good"
prefer stock "$bad"
kubectl -n "$NS" rollout restart deployment >/dev/null
for deploy in pricing stock coupons checkout; do
  kubectl -n "$NS" rollout status "deployment/$deploy" --timeout=180s
done
# The pods this replaced leave a moment after the rollout is done.
tries=0
until on=$(kubectl -n "$NS" get pods -l app=stock -o jsonpath='{.items[*].spec.nodeName}') && [ "$on" = "$bad" ]; do
  tries=$((tries + 1))
  [ "$tries" -lt 15 ] || fail "stock runs on $on instead of $bad, so nothing would be slow." \
    "Free up room on that node: kubectl describe node $bad"
  sleep 2
done

docker exec "$bad" tc qdisc replace dev eth0 root netem delay 80ms 2>/dev/null ||
  fail "this machine's kernel cannot delay packets (tc netem)." \
    "On Linux load the module and start again: sudo modprobe sch_netem. Some distributions ship it in linux-modules-extra."
echo "Ordering is slow, and coupons do not work: kubectl -n $NS logs deploy/checkout --tail=3"
