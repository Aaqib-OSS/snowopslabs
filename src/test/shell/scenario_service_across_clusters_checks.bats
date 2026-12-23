#!/usr/bin/env bats
# SPDX-License-Identifier: Apache-2.0
#
# service-across-clusters is graded by which cluster's pod answered. Each check
# runs against the solved pair, the untouched one, each shortcut, and a west
# cluster that is gone.

load 'helpers/stub'

setup() {
  stub_setup
  ROOT="$(project_root)"
  DRILL="$ROOT/scenarios/service-across-clusters"
  export PROJECT_ROOT="$ROOT" CLUSTER_NAME=lab LAB_STATE_DIR="$STUB_DIR/state" TMPDIR="$STUB_DIR"
  mkdir -p "$LAB_STATE_DIR"
  # The defaults are the solved pair.
  export HOME_MESH='1/1 remote clusters ready, 2 global-services' WEST_MESH='1/1 remote clusters ready'
  export HOME_STOCK='' WEST_STOCK=stock-w STOCK_ANSWER=stock-w
  export HOME_CATALOG=catalog-h WEST_CATALOG_IP=10.246.0.9 ANSWERS='catalog-h' COUNT=20
  export BACKENDS=$'mesh-shop/catalog  10.244.1.5:8080/TCP  k8s  active\nmesh-shop/catalog  10.246.0.9:8080/TCP  clustermesh  active'
  export SHARED=true CA=Y2E= VALUES='{}' CLUSTERS='' WEST_READY=0
  stub_script kubectl <<'STUB'
case "$*" in
  *west.kubeconfig*"get --raw=/readyz"*) exit "$WEST_READY" ;;
  *west.kubeconfig*"k8s-app=cilium"*) [ -z "$WEST_MESH" ] || echo "cilium-w west-cp" ;;
  *west.kubeconfig*"cilium-dbg status"*) echo "ClusterMesh:   $WEST_MESH" ;;
  *west.kubeconfig*"app=stock"*) printf '%s' "$WEST_STOCK" ;;
  *west.kubeconfig*"app=catalog"*) printf '%s' "$WEST_CATALOG_IP" ;;
  *west.kubeconfig*) ;;
  *"k8s-app=cilium"*) printf 'cilium-a cp\ncilium-b w1\n' ;;
  *"cilium-dbg status"*) echo "ClusterMesh:   $HOME_MESH" ;;
  *"get service catalog"*) printf '%s' "$SHARED" ;;
  *"db/show backends"*) printf '%s\n' "$BACKENDS" ;;
  *"app=stock"*) printf '%s' "$HOME_STOCK" ;;
  *"app=catalog"*) printf '%s' "$HOME_CATALOG" ;;
  *"http://stock/"*) printf '%s' "$STOCK_ANSWER" ;;
  *"http://catalog/"*) i=0; for a in $ANSWERS; do echo "$a"; i=$((i + 1)); done; while [ $i -lt "$COUNT" ]; do echo "${ANSWERS%% *}"; i=$((i + 1)); done ;;
  *"secret cilium-ca"*) printf '%s' "$CA" ;;
esac
STUB
  stub_script docker <<<'printf 172.19.0.9'
  stub_script kind <<<'case "$*" in "get clusters") printf "%s\n" "$CLUSTERS" ;; esac'
  stub_script helm <<<'case "$*" in "get values"*) printf "%s" "$VALUES" ;; esac'
}

teardown() { stub_teardown; }

@test "two clusters: the solved pair passes all three checks" {
  for check in clusters-connected stock-answers-from-west catalog-prefers-home; do
    run "$DRILL/checks/$check.sh"
    assert_success
  done
}

@test "two clusters: the untouched pair fails all three" {
  export HOME_MESH='' WEST_MESH='0/1 remote clusters ready' STOCK_ANSWER='' BACKENDS='mesh-shop/catalog  10.244.1.5:8080/TCP  k8s  active'
  for check in clusters-connected stock-answers-from-west catalog-prefers-home; do
    run "$DRILL/checks/$check.sh"
    [ "$status" -eq 1 ]
  done
}

@test "two clusters: connected on one side only fails, and names the nodes" {
  WEST_MESH='0/1 remote clusters ready' run "$DRILL/checks/clusters-connected.sh"
  [ "$status" -eq 1 ]
  [[ "$output" == *"west-cp: 0/1 remote clusters ready"* ]] || false
}

@test "two clusters: a west cluster that is gone fails every check with the way back" {
  export WEST_MESH='' WEST_STOCK='' WEST_CATALOG_IP=''
  for check in clusters-connected stock-answers-from-west catalog-prefers-home; do
    run "$DRILL/checks/$check.sh"
    [ "$status" -eq 1 ]
    [[ "$output" == *"labctl scenario up service-across-clusters --force"* ]] || false
  done
}

@test "two clusters: a stock pod started at home does not count as sharing" {
  HOME_STOCK=pod/stock-h STOCK_ANSWER=stock-h run "$DRILL/checks/stock-answers-from-west.sh"
  [ "$status" -eq 1 ]
  [[ "$output" == *"stock runs in your cluster now"* ]] || false
}

@test "two clusters: catalog no longer shared fails, though Cilium still lists the west pod" {
  SHARED='' run "$DRILL/checks/catalog-prefers-home.sh"
  [ "$status" -eq 1 ]
  [[ "$output" == *"not shared in your cluster"* ]] || false
}

@test "two clusters: catalog without a west backend fails, whatever its annotations say" {
  BACKENDS=$'mesh-shop/catalog  10.244.1.5:8080/TCP  k8s  active\nmesh-shop/stock  10.246.0.9:8080/TCP  clustermesh  active' run "$DRILL/checks/catalog-prefers-home.sh"
  [ "$status" -eq 1 ]
  [[ "$output" == *"no backend in the west cluster"* ]] || false
}

@test "two clusters: requests that leave while the local pod is healthy fail" {
  ANSWERS='catalog-h catalog-w catalog-w' run "$DRILL/checks/catalog-prefers-home.sh"
  [ "$status" -eq 1 ]
  [[ "$output" == *"2 of 20 requests left"* ]] || false
}

@test "two clusters: catalog scaled to zero, or answering part of the time, fails" {
  HOME_CATALOG='' run "$DRILL/checks/catalog-prefers-home.sh"
  [ "$status" -eq 1 ]
  [[ "$output" == *"no running pod in your cluster"* ]] || false
  COUNT=15 run "$DRILL/checks/catalog-prefers-home.sh"
  [ "$status" -eq 1 ]
  [[ "$output" == *"only 15 of 20"* ]] || false
}

@test "two clusters: staging needs the lab's Cilium" {
  CA='' run "$DRILL/scripts/stage-west.sh"
  [ "$status" -ne 0 ]
  [[ "$output" == *"CNI_PROVIDER=cilium"* ]] || false
  refute_called kind "create cluster"
}

@test "two clusters: staging builds the west cluster once and keeps one that answers" {
  run "$DRILL/scripts/stage-west.sh"
  assert_success
  assert_called kind "create cluster --name lab-west"
  assert_called helm "--kubeconfig $LAB_STATE_DIR/west.kubeconfig"
  : >"$STUB_LOG"
  CLUSTERS=lab-west run "$DRILL/scripts/stage-west.sh"
  assert_success
  refute_called kind "create cluster"
  refute_called kind "delete cluster"
}

@test "two clusters: a west cluster that does not answer is built again" {
  CLUSTERS=lab-west WEST_READY=1 run "$DRILL/scripts/stage-west.sh"
  assert_success
  assert_called kind "delete cluster --name lab-west"
  assert_called kind "create cluster --name lab-west"
}

@test "two clusters: teardown deletes the west cluster and disconnects yours, and runs twice" {
  touch "$LAB_STATE_DIR/west.kubeconfig"
  export PROJECT_ROOT="$STUB_DIR/lab"
  mkdir -p "$PROJECT_ROOT/platform/network/cilium"
  echo 'echo reinstalled >"$STUB_DIR/reinstalled"' >"$PROJECT_ROOT/platform/network/cilium/install.sh"
  CLUSTERS=lab-west VALUES='{"clustermesh":{}}' run "$DRILL/scripts/unstage-west.sh"
  assert_success
  assert_called kind "delete cluster --name lab-west"
  [ -f "$STUB_DIR/reinstalled" ]
  [ ! -f "$LAB_STATE_DIR/west.kubeconfig" ]
  rm "$STUB_DIR/reinstalled"
  run "$DRILL/scripts/unstage-west.sh"
  assert_success
  [ ! -f "$STUB_DIR/reinstalled" ]
}
