#!/usr/bin/env bats
# SPDX-License-Identifier: Apache-2.0
#
# pod-ip-exhaustion grades an address plan by the blocks the nodes hold and
# the addresses the pods have. Each check runs against the solved lab, plans
# that do not fit, and pods left on the old range.

load 'helpers/stub'

setup() {
  stub_setup
  DRILL="$(project_root)/scenarios/pod-ip-exhaustion"
  # The defaults are the solved lab.
  export BLOCKS=$'cp 10.61.0.0/25\nw1 10.61.0.128/25\nw2 10.61.1.0/25' REPLICAS='30 30'
  export PODS=$'ip-lab/web-1  10.61.0.130\nkube-system/etcd true 172.18.0.2'
  export WEB=$'web-1 10.61.0.130 w1\nweb-2 10.61.1.9 w2\nweb-3 10.61.1.10 w2' W2=web-2 SERVICE=web-3
  export READY=False OURS=1 FAILED=event/web-9
  stub_script sleep <<<'exit 0'
  stub_script helm <<<'exit 0'
  stub_script kubectl <<'STUB'
case "$*" in
  *"get ciliumnodes"*) printf '%s\n' "$BLOCKS" ;;
  *"get deployment web"*) printf '%s' "$REPLICAS" ;;
  *"get pods -A"*) printf '%s\n' "$PODS" ;;
  *"get pods -l app=web"*) printf '%s\n' "$WEB" ;;
  *"http://10.61.0.130"*) printf web-1 ;;
  *"http://10.61.1.9"*) printf '%s' "$W2" ;;
  *"http://web.ip-lab"*) printf '%s' "$SERVICE" ;;
  *"control-plane"*) printf 172.18.0.2 ;;
  *"get nodes"*) printf '%s\n' "$READY" ;;
  *"get namespace ip-lab"*) exit "$OURS" ;;
  *"FailedCreatePodSandBox"*) printf '%s' "$FAILED" ;;
esac
STUB
}

teardown() { stub_teardown; }

refused() {
  run "$DRILL/checks/$1.sh"
  [ "$status" -eq 1 ]
  [[ "$output" == *"$2"* ]] || false
}

@test "pod addresses: the solved lab passes all three checks, with /25 blocks or /24" {
  for check in new-plan-fits web-has-all-pods web-answers-everywhere; do
    run "$DRILL/checks/$check.sh"
    assert_success
  done
  BLOCKS=$'cp 10.61.0.0/24\nw1 10.61.1.0/24' run "$DRILL/checks/new-plan-fits.sh"
  assert_success
}

@test "pod addresses: a node on the old range, or without a block, fails" {
  BLOCKS=$'cp 10.61.0.0/25\nw1 10.60.0.16/28' refused new-plan-fits "w1 10.60.0.16/28"
  BLOCKS=$'cp 10.61.0.0/25\nw1 ' refused new-plan-fits "hold no block of the new range"
  BLOCKS='' refused new-plan-fits "no node has a block"
}

@test "pod addresses: blocks too small for 110 pods or too large for 200 nodes fail" {
  BLOCKS=$'cp 10.61.0.0/26' refused new-plan-fits "no room for 110 pods"
  BLOCKS=$'cp 10.61.0.0/23' refused new-plan-fits "used up before 200 nodes"
}

@test "pod addresses: fewer pods than the shop needs fails, scaled down or stuck" {
  REPLICAS='12 12' refused web-has-all-pods "scaled down to 12"
  REPLICAS='30 21' refused web-has-all-pods "21 of web's 30 pods"
  REPLICAS='30 ' refused web-has-all-pods "0 of web's 30 pods"
  REPLICAS='' refused web-has-all-pods "no Deployment named web"
}

@test "pod addresses: a pod left on the old range fails, whatever namespace it is in" {
  PODS=$'ip-lab/web-1  10.61.0.130\nkube-system/coredns-a  10.60.0.20' refused web-has-all-pods "kube-system/coredns-a 10.60.0.20"
}

@test "pod addresses: pods that cannot be reached on another node, or by name, fail" {
  W2='' refused web-answers-everywhere "cannot reach web-2 (10.61.1.9) on w2"
  SERVICE='' refused web-answers-everywhere "from the Service by its name"
  WEB='web-1 10.61.0.130 w1' refused web-answers-everywhere "does not run on both workers"
}

@test "pod addresses stage: a cluster that has another network plugin is left alone" {
  READY=True run "$DRILL/scripts/stage-small-plan.sh"
  [ "$status" -eq 1 ]
  [[ "$output" == *"CNI_PROVIDER=none"* ]] || false
  refute_called helm "install"
}

@test "pod addresses stage: Cilium starts with a /28 for each node" {
  run "$DRILL/scripts/stage-small-plan.sh"
  assert_success
  assert_called helm "clusterPoolIPv4PodCIDRList={10.60.0.0/26}"
  assert_called helm "clusterPoolIPv4MaskSize=28"
}

@test "pod addresses stage: nothing to solve is an error, not a drill" {
  run "$DRILL/scripts/grow-web.sh"
  assert_success
  assert_called kubectl "scale deployment web --replicas=30"
  FAILED='' run "$DRILL/scripts/grow-web.sh"
  [ "$status" -eq 1 ]
  [[ "$output" == *"nothing to solve"* ]] || false
}
