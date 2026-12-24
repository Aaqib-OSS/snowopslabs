#!/usr/bin/env bats
# SPDX-License-Identifier: Apache-2.0
#
# second-pod-network reads interfaces, routes and answers from inside the two
# pods. Each check runs against the solved lab, the untouched one, each
# shortcut, and pods that do not answer.

load 'helpers/stub'

setup() {
  stub_setup
  ROOT="$(project_root)"
  DRILL="$ROOT/scenarios/second-pod-network"
  # The defaults are the solved lab.
  export STORE_IF=$'1: lo inet 127.0.0.1/8\n2: eth0 inet 10.244.1.5/24\n3: net1 inet 10.50.0.10/24'
  export BACKUP_IF=$'1: lo inet 127.0.0.1/8\n2: eth0 inet 10.244.2.5/24\n3: net1 inet 10.50.0.20/24'
  export NODES=$'w1\nw2' ANSWER='stored for 10.50.0.20' ROUTE='via 10.244.1.1 dev eth0 src 10.244.1.5' HIJACK=none DNS=10.96.0.1 CILIUM=1
  stub_script kubectl <<'STUB'
case "$*" in
  *"exec deploy/store -- ip -4 -o addr show"*) printf '%s\n' "$STORE_IF" ;;
  *"exec deploy/backup -- ip -4 -o addr show"*) printf '%s\n' "$BACKUP_IF" ;;
  *"cat /etc/resolv.conf"*) printf 'search svc.cluster.local\nnameserver 10.96.0.10\n' ;;
  *"ip -4 route get $HIJACK"*) echo "$HIJACK via 10.50.0.10 dev net1 src 10.50.0.20" ;;
  *"ip -4 route get"*) printf 'to %s\n    cache\n' "$ROUTE" ;;
  *"dig +short"*) printf '%s' "$DNS" ;;
  *"nc -w 3"*) printf '%s\n' "$ANSWER" ;;
  *"spec.nodeName"*) printf '%s\n' "$NODES" ;;
  *"get daemonset cilium"*) exit "$CILIUM" ;;
  *"get nodes"*) printf 'cp w1' ;;
esac
STUB
  stub_command docker
  stub_command sleep
}

teardown() { stub_teardown; }

@test "second network: the solved lab passes all three checks" {
  for check in both-pods-attached backup-uses-storage-network pod-network-unchanged; do
    run "$DRILL/checks/$check.sh"
    assert_success
  done
}

@test "second network: the untouched lab fails all three" {
  export STORE_IF='2: eth0 inet 10.244.1.5/24' BACKUP_IF='2: eth0 inet 10.244.2.5/24' ANSWER=''
  for check in both-pods-attached backup-uses-storage-network pod-network-unchanged; do
    run "$DRILL/checks/$check.sh"
    [ "$status" -eq 1 ]
  done
}

@test "second network: one pod attached, the address on eth0, and no pod fail" {
  BACKUP_IF='2: eth0 inet 10.244.2.5/24' run "$DRILL/checks/both-pods-attached.sh"
  [ "$status" -eq 1 ]
  [[ "$output" == *"backup pod has no interface with 10.50.0.20/24"* ]] || false
  STORE_IF='2: eth0 inet 10.50.0.10/24' run "$DRILL/checks/both-pods-attached.sh"
  [ "$status" -eq 1 ]
  [[ "$output" == *"on eth0"* ]] || false
  STORE_IF='' run "$DRILL/checks/both-pods-attached.sh"
  [ "$status" -eq 1 ]
  [[ "$output" == *"did not answer"* ]] || false
}

@test "second network: one node, or the wrong source address, is not a pass" {
  NODES=w1 run "$DRILL/checks/backup-uses-storage-network.sh"
  [ "$status" -eq 1 ]
  [[ "$output" == *"do not run on two nodes"* ]] || false
  ANSWER='stored for 10.50.0.99' run "$DRILL/checks/backup-uses-storage-network.sh"
  [ "$status" -eq 1 ]
  [[ "$output" == *"saw another address"* ]] || false
}

@test "second network: traffic taken over by the storage network fails" {
  # The whole default route, either half of it, or only the way to cluster DNS.
  for HIJACK in 1.1.1.1 198.51.100.1 10.96.0.10; do
    export HIJACK
    run "$DRILL/checks/pod-network-unchanged.sh"
    [ "$status" -eq 1 ]
    [[ "$output" == *"to $HIJACK does not leave through eth0"* ]] || false
  done
  export HIJACK=none
  ROUTE='' run "$DRILL/checks/pod-network-unchanged.sh"
  [ "$status" -eq 1 ]
}

@test "second network: no DNS answer fails, and dig's timeout message is not an answer" {
  for answer in '' $';; communications error to 10.96.0.10#53: timed out\n;; no servers could be reached'; do
    DNS="$answer" run "$DRILL/checks/pod-network-unchanged.sh"
    [ "$status" -eq 1 ]
    [[ "$output" == *"no longer resolves"* ]] || false
  done
}

@test "second network: the stage refuses Cilium and waits for Multus on every node" {
  run "$DRILL/scripts/check-plugin.sh"
  assert_success
  CILIUM=0 run "$DRILL/scripts/check-plugin.sh"
  [ "$status" -eq 1 ]
  [[ "$output" == *"unset CNI_PROVIDER"* ]] || false
  run "$DRILL/scripts/stage-multus.sh"
  assert_success
  assert_called docker "exec w1 sh -c"
  stub_script docker <<<'exit 1'
  run "$DRILL/scripts/stage-multus.sh"
  [ "$status" -eq 1 ]
  [[ "$output" == *"did not write its configuration on cp"* ]] || false
}

@test "second network: teardown cleans Multus off every node" {
  run "$DRILL/scripts/remove-multus.sh"
  assert_success
  assert_called docker "exec cp sh -c rm -rf /etc/cni/net.d/"
  assert_called docker "exec w1 sh -c"
}
