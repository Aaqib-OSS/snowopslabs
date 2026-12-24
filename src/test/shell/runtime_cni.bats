#!/usr/bin/env bats
# SPDX-License-Identifier: Apache-2.0
#
# CNI_PROVIDER: the network plugin a kind cluster is built with, and the k3d
# profile's refusal of it.

load 'helpers/stub'

setup() {
  stub_setup
  stub_command k3d docker helm
  ROOT="$(project_root)"
  export REACHABLE_WAIT=0 SNOWOPS_HOME="$STUB_DIR/home" CLUSTERS="" CILIUM=""
  unset LAB_STATE_DIR SNOWOPS_LAB_KUBECONFIG SNOWOPS_USER_KUBECONFIG CNI_PROVIDER KIND_NODE_IMAGE REGISTRY_MIRRORS
  stub_when k3d "cluster list" 1
  # kind keeps a copy of the config it was given; $CLUSTERS already exist.
  stub_script kind <<EOF
case "\$*" in
  *"get clusters"*) echo "\$CLUSTERS" ;;
  *"get nodes"*) echo testcluster-control-plane ;;
  *"get kubeconfig"*) echo "    server: https://127.0.0.1:6443" ;;
  *"create cluster"*)
    while [ \$# -gt 0 ]; do
      [ "\$1" = --config ] && cp "\$2" "$STUB_DIR/kind-config.yaml"
      shift
    done
    ;;
esac
EOF
  stub_script kubectl <<'EOF'
case "$*" in
  *"get daemonset cilium -o name"*) [ -n "$CILIUM" ] && echo daemonset.apps/cilium ;;
esac
exit 0
EOF
}

teardown() {
  stub_teardown
}

@test "kind keeps its own plugin when CNI_PROVIDER is unset" {
  run bash "$ROOT/runtimes/kind/up.sh" testcluster
  assert_success
  ! grep -q "networking:" "$STUB_DIR/kind-config.yaml"
  assert_called kind "--wait 120s"
  refute_called helm "upgrade --install"
}

@test "cilium builds a cluster without kindnet or kube-proxy, then installs Cilium" {
  CNI_PROVIDER=cilium run bash "$ROOT/runtimes/kind/up.sh" testcluster
  assert_success
  grep -q "disableDefaultCNI: true" "$STUB_DIR/kind-config.yaml"
  grep -q "kubeProxyMode: none" "$STUB_DIR/kind-config.yaml"
  assert_called kind "--wait 0s"
  assert_called helm "upgrade --install cilium"
  assert_called helm "cluster.name=testcluster"
  [[ "$output" == *"is ready"* ]] || false
}

@test "none builds a cluster without a plugin, keeps kube-proxy and says what to do" {
  CNI_PROVIDER=none run bash "$ROOT/runtimes/kind/up.sh" testcluster
  assert_success
  grep -q "disableDefaultCNI: true" "$STUB_DIR/kind-config.yaml"
  ! grep -q "kubeProxyMode" "$STUB_DIR/kind-config.yaml"
  refute_called helm "upgrade --install"
  [[ "$output" == *"no network plugin"* ]] || false
  [[ "$output" == *"labctl platform up network/cilium"* ]] || false
  [[ "$output" != *"is ready"* ]] || false
}

@test "an unknown CNI_PROVIDER stops before anything is created" {
  CNI_PROVIDER=calico run bash "$ROOT/runtimes/kind/up.sh" testcluster
  [ "$status" -eq 1 ]
  [[ "$output" == *"CNI_PROVIDER='calico'"* ]] || false
  refute_called kind "create cluster"
}

@test "an existing cluster that lost its Cilium install gets it" {
  export CLUSTERS=testcluster
  CNI_PROVIDER=cilium run bash "$ROOT/runtimes/kind/up.sh" testcluster
  assert_success
  refute_called kind "create cluster"
  assert_called helm "upgrade --install cilium"
}

@test "an existing cluster that runs Cilium is left as it is" {
  export CLUSTERS=testcluster CILIUM=1
  CNI_PROVIDER=cilium run bash "$ROOT/runtimes/kind/up.sh" testcluster
  assert_success
  refute_called helm "upgrade --install"
}

@test "a pinned node image is written at the level of the node's other keys" {
  KIND_NODE_IMAGE=kindest/node:v9.9.9 run bash "$ROOT/runtimes/kind/up.sh" testcluster
  assert_success
  [ "$(grep -c '^    image: kindest/node:v9.9.9$' "$STUB_DIR/kind-config.yaml")" -eq 2 ]
}

@test "k3d refuses CNI_PROVIDER and points at kind" {
  CNI_PROVIDER=cilium run bash "$ROOT/runtimes/k3d/up.sh" testcluster
  [ "$status" -eq 1 ]
  [[ "$output" == *"PROFILE=kind"* ]] || false
  refute_called k3d "cluster create"
}
