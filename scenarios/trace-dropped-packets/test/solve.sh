#!/bin/sh
# Gives the node agent the whole pod network instead of a list of nodes.
set -eu
. "$PROJECT_ROOT/src/test/cluster/solve-lib.sh"

range=$(kubectl -n kube-system get configmap kubeadm-config -o jsonpath='{.data.ClusterConfiguration}' | sed -n 's/^ *podSubnet: *//p')
kubectl -n node-guard patch configmap node-guard --type merge -p "{\"data\":{\"pod-ranges\":\"$range\"}}"
kubectl -n node-guard rollout restart daemonset/node-guard
kubectl -n node-guard rollout status daemonset/node-guard --timeout=180s
answered() {
  for till in $(kubectl -n trace-lab get pods -l app=till -o name); do
    for ip in $(kubectl -n trace-lab get pods -l app=ledger -o 'jsonpath={.items[*].status.podIP}'); do
      kubectl -n trace-lab exec "$till" -- curl -s -m 3 -o /dev/null "http://$ip:7400/hostname" || return 1
    done
  done
}
wait_until 90 "every till reaching every ledger" answered
