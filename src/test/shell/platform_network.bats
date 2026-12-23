#!/usr/bin/env bats
# SPDX-License-Identifier: Apache-2.0
#
# platform/network/cilium: the refusal on a cluster that already has a network
# plugin, the API address the agents get without kube-proxy, and an uninstall
# that also removes the CRDs the operator made.

load 'helpers/stub'

setup() {
  stub_setup
  ROOT="$(project_root)"
  DIR="$ROOT/platform/network/cilium"
  stub_command helm
  cluster
}

teardown() {
  stub_teardown
}

# cluster stubs kubectl as a kind cluster. CILIUM=1 has its DaemonSet, READY is
# the nodes' Ready condition, KUBE_PROXY=1 still runs kube-proxy.
cluster() {
  export CILIUM="${CILIUM:-}" READY="${READY:-False}" KUBE_PROXY="${KUBE_PROXY:-}"
  stub_script kubectl <<'STUB'
case "$*" in
  *"get daemonset cilium -o name"*) [ -n "$CILIUM" ] && echo daemonset.apps/cilium ;;
  *"get daemonset kube-proxy"*) [ -n "$KUBE_PROXY" ] && echo daemonset.apps/kube-proxy ;;
  *"get nodes"*) printf '%s\n%s\n' "$READY" "$READY" ;;
  *"get configmap cluster-info"*)
    [ -n "${NO_INFO:-}" ] || printf 'clusters:\n- cluster:\n    server: https://lab-control-plane:6443\n' ;;
  *"get crd -o name"*)
    printf 'customresourcedefinition.apiextensions.k8s.io/%s\n' \
      ciliumnodes.cilium.io ciliumnetworkpolicies.cilium.io gateways.gateway.networking.k8s.io ;;
esac
exit 0
STUB
}

@test "install gives the agents the API server's own address and the lab's name" {
  CLUSTER_NAME=mylab CILIUM_CHART_VERSION=9.9.9 run bash "$DIR/install.sh"
  assert_success
  assert_called helm "upgrade --install cilium cilium --repo https://helm.cilium.io --version 9.9.9 --namespace kube-system"
  assert_called helm "k8sServiceHost=lab-control-plane --set-string k8sServicePort=6443"
  assert_called helm "cluster.name=mylab"
}

@test "install waits for the agents before it waits for the nodes" {
  run bash "$DIR/install.sh"
  assert_success
  agents="$(grep -n "rollout status daemonset/cilium" "$STUB_LOG" | cut -d: -f1)"
  nodes="$(grep -n "wait --for=condition=Ready nodes" "$STUB_LOG" | cut -d: -f1)"
  [ "$agents" -lt "$nodes" ]
}

@test "install refuses a cluster that already has a network plugin" {
  export READY=True
  run bash "$DIR/install.sh"
  [ "$status" -eq 1 ]
  [[ "$output" == *"already has a network plugin"* ]] || false
  [[ "$output" == *"CNI_PROVIDER=cilium"* ]] || false
  refute_called helm "upgrade"
}

@test "install runs again on a cluster whose plugin is Cilium" {
  export READY=True CILIUM=1
  run bash "$DIR/install.sh"
  assert_success
  assert_called helm "upgrade --install cilium"
}

@test "install leaves the API address to the chart when the cluster does not publish it" {
  export NO_INFO=1
  run bash "$DIR/install.sh"
  assert_success
  refute_called helm "k8sServiceHost"
}

@test "install cuts a cluster name to the 32 characters Cilium accepts" {
  CLUSTER_NAME=a-cluster-name-that-is-longer-than-cilium-takes run bash "$DIR/install.sh"
  assert_success
  assert_called helm "cluster.name=a-cluster-name-that-is-longer-th "
}

@test "install says how to remove a kube-proxy it has replaced" {
  export KUBE_PROXY=1
  run bash "$DIR/install.sh"
  assert_success
  [[ "$output" == *"delete daemonset,configmap kube-proxy"* ]] || false
}

@test "a failed chart install fails the script" {
  stub_when helm "upgrade --install" 1
  run bash "$DIR/install.sh"
  [ "$status" -ne 0 ]
  refute_called kubectl "rollout status"
}

@test "uninstall removes the release and only Cilium's CRDs" {
  stub_when helm "status cilium" 0 "STATUS: deployed"
  run bash "$DIR/uninstall.sh"
  assert_success
  assert_called helm "uninstall cilium"
  assert_called kubectl "delete customresourcedefinition.apiextensions.k8s.io/ciliumnodes.cilium.io"
  refute_called kubectl "delete customresourcedefinition.apiextensions.k8s.io/gateways"
}

@test "uninstall without a release exits cleanly" {
  stub_when helm "status cilium" 1
  run bash "$DIR/uninstall.sh"
  assert_success
  refute_called helm "uninstall"
}

@test "status says Cilium is not installed on another cluster" {
  run bash "$DIR/status.sh"
  assert_success
  [[ "$output" == *"Cilium is not installed"* ]] || false
}
