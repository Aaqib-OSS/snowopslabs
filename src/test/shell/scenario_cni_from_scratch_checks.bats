#!/usr/bin/env bats
# SPDX-License-Identifier: Apache-2.0
#
# cni-from-scratch grades a cluster network from its nodes, addresses and
# requests. Each check runs against the solved cluster, the bare one, each
# shortcut, and a cluster that cannot answer.

load 'helpers/stub'

setup() {
  stub_setup
  ROOT="$(project_root)"
  DRILL="$ROOT/scenarios/cni-from-scratch"
  export CLUSTER_NAME=lab
  # The defaults are the solved cluster.
  export NODES=$'cp True ok\nw1 True ok\nw2 True ok' DNS=2
  export BLOCKS=$'cp 10.60.0.0/25\nw1 10.60.0.128/25\nw2 10.60.1.0/25'
  export PODS=$'web-1 w1 10.60.0.140\nweb-2 w2 10.60.1.9\nclient-1 w1 10.60.0.141'
  export WEB=$'web-1 10.60.0.140 w1\nweb-2 10.60.1.9 w2'
  export CROSS=web-2 BY_NAME=web-1 BY_IP=web-1 BY_PORT=web-2 PROXY=1
  export AGENTS=$'cilium-a cp\ncilium-b w1' RULES='-A CILIUM_FORWARD -j ACCEPT' RULES_RC=0 HAS_BRIEF=1 HAS_RELEASE=0
  stub_script kubectl <<'STUB'
case "$*" in
  *"get pods -A"*) printf 'kube-system coredns-1 host=\nkube-system kube-proxy-1 host=true\n' ;;
  *"get nodes"*"Ready"*"message"*) printf '%s\n' "$NODES" ;;
  *"get nodes"*"Ready"*) printf '%s\n' "$NODES" | awk '{ print $2 }' ;;
  *"get nodes"*"control-plane"*) printf 172.18.0.2 ;;
  *"get nodes"*) printf '%s\n' "$NODES" | awk '{ print $1 }' ;;
  *"deployment coredns"*) printf '%s' "$DNS" ;;
  *"get ciliumnodes"*) printf '%s\n' "$BLOCKS" ;;
  *"get pods -l app=web"*) printf '%s\n' "$WEB" ;;
  *"get pods -l k8s-app=cilium"*) printf '%s\n' "$AGENTS" ;;
  *"-n net-lab get pods"*) printf '%s\n' "$PODS" ;;
  *"get service web"*) printf 10.96.0.60 ;;
  *"http://10.60.0.140:"*) printf web-1 ;;
  *"http://10.60.1.9:"*) printf '%s' "$CROSS" ;;
  *"http://web.net-lab"*) printf '%s' "$BY_NAME" ;;
  *"http://10.96.0.60/"*) printf '%s' "$BY_IP" ;;
  *"http://172.18.0.2:30060/"*) printf '%s' "$BY_PORT" ;;
  *"get daemonset kube-proxy"*) exit "$PROXY" ;;
  *"iptables-save"*) printf '%s\n' "$RULES"; exit "$RULES_RC" ;;
  *"get configmap network-brief"*) exit "$HAS_BRIEF" ;;
esac
exit 0
STUB
  stub_command docker
  stub_script helm <<<'case "$*" in status*) exit "$HAS_RELEASE" ;; esac'
}

teardown() { stub_teardown; }

@test "cni: the solved cluster passes all four checks" {
  for check in nodes-ready pod-range-follows-brief pods-talk-across-nodes kube-proxy-replaced; do
    run "$DRILL/checks/$check.sh"
    assert_success
  done
}

@test "cni nodes: a NotReady node fails with its own reason" {
  NODES=$'cp True ok\nw1 False cni plugin not initialized' run "$DRILL/checks/nodes-ready.sh"
  [ "$status" -eq 1 ]
  [[ "$output" == *"w1 False cni plugin not initialized"* ]] || false
  DNS='' run "$DRILL/checks/nodes-ready.sh"
  [ "$status" -eq 1 ]
  [[ "$output" == *"CoreDNS is not"* ]] || false
}

@test "cni range: another range, another mask and no Cilium fail" {
  BLOCKS=$'cp 10.244.0.0/24\nw1 10.244.1.0/24' run "$DRILL/checks/pod-range-follows-brief.sh"
  [ "$status" -eq 1 ]
  [[ "$output" == *"not a /25"* ]] || false
  BLOCKS=$'cp 10.60.0.0/24\nw1 10.60.1.0/24' run "$DRILL/checks/pod-range-follows-brief.sh"
  [ "$status" -eq 1 ]
  BLOCKS='' run "$DRILL/checks/pod-range-follows-brief.sh"
  [ "$status" -eq 1 ]
  [[ "$output" == *"no node has a block"* ]] || false
}

@test "cni range: a pod that is pending or holds another node's address fails" {
  PODS='web-1 w1 10.60.1.7' run "$DRILL/checks/pod-range-follows-brief.sh"
  [ "$status" -eq 1 ]
  [[ "$output" == *"web-1 w1 10.60.1.7"* ]] || false
  PODS='web-1 w1' run "$DRILL/checks/pod-range-follows-brief.sh"
  [ "$status" -eq 1 ]
}

@test "cni traffic: one node only, a dead link between nodes and a dead name fail" {
  WEB=$'web-1 10.60.0.140 w1' run "$DRILL/checks/pods-talk-across-nodes.sh"
  [ "$status" -eq 1 ]
  [[ "$output" == *"runs on 1 node"* ]] || false
  CROSS='' run "$DRILL/checks/pods-talk-across-nodes.sh"
  [ "$status" -eq 1 ]
  [[ "$output" == *"cannot reach web-2 (10.60.1.9) on w2"* ]] || false
  BY_NAME='' run "$DRILL/checks/pods-talk-across-nodes.sh"
  [ "$status" -eq 1 ]
  [[ "$output" == *"by its name"* ]] || false
}

@test "cni proxy: a running kube-proxy and the rules it left both fail" {
  PROXY=0 run "$DRILL/checks/kube-proxy-replaced.sh"
  [ "$status" -eq 1 ]
  [[ "$output" == *"still runs"* ]] || false
  RULES=$'-A KUBE-SVC-AAA -j KUBE-SEP-1\n-A KUBE-SVC-BBB -j KUBE-SEP-2' run "$DRILL/checks/kube-proxy-replaced.sh"
  [ "$status" -eq 1 ]
  [[ "$output" == *"cp still has 2"* ]] || false
}

@test "cni proxy: unreadable rules, no agent and dead Services are not a pass" {
  RULES_RC=1 run "$DRILL/checks/kube-proxy-replaced.sh"
  [ "$status" -eq 1 ]
  [[ "$output" == *"could not read"* ]] || false
  AGENTS='' run "$DRILL/checks/kube-proxy-replaced.sh"
  [ "$status" -eq 1 ]
  [[ "$output" == *"no Cilium agent"* ]] || false
  BY_IP='' run "$DRILL/checks/kube-proxy-replaced.sh"
  [ "$status" -eq 1 ]
  [[ "$output" == *"cluster IP 10.96.0.60"* ]] || false
  BY_PORT='' run "$DRILL/checks/kube-proxy-replaced.sh"
  [ "$status" -eq 1 ]
  [[ "$output" == *"node port 30060"* ]] || false
}

@test "cni stage: starts on a bare cluster and refuses one with a network of its own" {
  NODES=$'cp False x\nw1 False x' run "$DRILL/scripts/stage-no-plugin.sh"
  assert_success
  refute_called helm "uninstall"
  run "$DRILL/scripts/stage-no-plugin.sh"
  [ "$status" -eq 1 ]
  [[ "$output" == *"CNI_PROVIDER=none"* ]] || false
  refute_called helm "uninstall"
}

@test "cni stage: takes out the plugin an earlier run of the drill installed" {
  HAS_BRIEF=0 run "$DRILL/scripts/stage-no-plugin.sh"
  assert_success
  assert_called helm "uninstall cilium -n kube-system"
}

@test "cni remove: cleans every node and puts kube-proxy back when it is gone" {
  run "$DRILL/scripts/remove-plugin.sh"
  assert_success
  assert_called docker "exec w1 sh -c"
  assert_called docker "exec lab-control-plane kubeadm init phase addon kube-proxy"
  grep -q "umount /var/run/cilium/cgroupv2" "$STUB_LOG"
  # Only pods that held an address from the plugin start over.
  assert_called kubectl "-n kube-system delete pod coredns-1"
  refute_called kubectl "delete pod kube-proxy-1"
  : >"$STUB_LOG"
  PROXY=0 HAS_RELEASE=1 run "$DRILL/scripts/remove-plugin.sh"
  assert_success
  refute_called docker "kubeadm"
  refute_called helm "uninstall"
}
