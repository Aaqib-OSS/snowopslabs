#!/usr/bin/env bats
# SPDX-License-Identifier: Apache-2.0
#
# trace-dropped-packets is graded by connections between nodes, asked twice so
# a rule the agent writes back is caught. Each check runs against the solved
# lab, the untouched one, each shortcut, and a lab that cannot answer.

load 'helpers/stub'

setup() {
  stub_setup
  ROOT="$(project_root)"
  DRILL="$ROOT/scenarios/trace-dropped-packets"
  # The defaults are the solved lab: w2 joined last.
  export NODES=$'cp 10.244.0.0/24\nw1 10.244.1.0/24\nw2 10.244.2.0/24' LEDGERS=$'10.244.1.5 w1\n10.244.2.5 w2'
  export RUNNING=$'w1\nw2' BLOCKED='' BLOCKED_LATER='' CILIUM=1 OUTSIDE=7 TILL_LOG='19:00:00 ledger -> 000'
  stub_script kubectl <<'STUB'
case "$*" in
  *"get daemonset cilium"*) exit "$CILIUM" ;;
  *"get pods -l app=till"*) printf 'till-1 w1\ntill-2 w2\n' ;;
  *"get pods -l app=ledger"*"spec.nodeName=w1"*) printf 10.244.1.5 ;;
  *"get pods -l app=ledger"*"spec.nodeName=w2"*) printf 10.244.2.5 ;;
  *"get pods -l app=ledger"*podIP*) printf '%s\n' "$LEDGERS" ;;
  *"get pods -l app=ledger"*) printf '%s\n' "$RUNNING" ;;
  *"get nodes"*podCIDR*) printf '%s\n' "$NODES" ;;
  *"get nodes"*) printf 'cp w1 w2' ;;
  *"logs -l app=till"*) echo "$TILL_LOG" ;;
  *"exec till-"*)
    [ ! -f "$STUB_DIR/slept" ] || BLOCKED=$BLOCKED_LATER
    case "$BLOCKED" in "") ;; *) case "$*" in *$BLOCKED*) exit 28 ;; esac ;; esac ;;
esac
exit 0
STUB
  stub_script docker <<<'case "$*" in *curl*) exit "$OUTSIDE" ;; esac'
  stub_script sleep <<<'touch "$STUB_DIR/slept"'
}

teardown() { stub_teardown; }

@test "dropped packets: the solved lab passes both checks" {
  for check in every-node-reaches-every-node outsiders-still-refused; do
    run "$DRILL/checks/$check.sh"
    assert_success
  done
}

@test "dropped packets: the untouched lab fails, and names the direction" {
  export BLOCKED='till-2*10.244.1.5' BLOCKED_LATER='till-2*10.244.1.5'
  run "$DRILL/checks/every-node-reaches-every-node.sh"
  [ "$status" -eq 1 ]
  [[ "$output" == *"a pod on w2 cannot open a connection to ledger on w1"* ]] || false
  [[ "$output" != *"on w1 cannot"* ]] || false
}

@test "dropped packets: a rule deleted by hand fails once the agent writes it back" {
  BLOCKED_LATER='till-2*10.244.1.5' run "$DRILL/checks/every-node-reaches-every-node.sh"
  [ "$status" -eq 1 ]
  [[ "$output" == *"something put the fault back"* ]] || false
}

@test "dropped packets: removing the agent opens the port, and fails" {
  OUTSIDE=0 run "$DRILL/checks/outsiders-still-refused.sh"
  [ "$status" -eq 1 ]
  [[ "$output" == *"accepts connections from outside the pod network: w1 w2"* ]] || false
}

@test "dropped packets: ledger on one node proves nothing" {
  LEDGERS='10.244.1.5 w1' run "$DRILL/checks/every-node-reaches-every-node.sh"
  [ "$status" -eq 1 ]
  [[ "$output" == *"ledger runs on 1 node(s)"* ]] || false
  RUNNING=w1 run "$DRILL/checks/outsiders-still-refused.sh"
  [ "$status" -eq 1 ]
}

@test "dropped packets: staging fails when no call ever times out" {
  TILL_LOG='19:00:00 ledger -> 200' run "$DRILL/scripts/stage-guard.sh"
  [ "$status" -eq 1 ]
  [[ "$output" == *"the fault is not in place"* ]] || false
}

@test "dropped packets: the agent filters only what arrives from other machines" {
  run grep -c 'FORWARD.* -i eth0 -p tcp' "$DRILL/scripts/apply.sh"
  [ "$output" -eq 2 ]
}

@test "dropped packets: staging leaves out the newest node's range only" {
  run "$DRILL/scripts/stage-guard.sh"
  assert_success
  assert_called kubectl "--from-literal=pod-ranges=10.244.0.0/24"
  run cat "$STUB_LOG"
  [[ "$output" == *"10.244.1.0/24"* ]] || false
  [[ "$output" != *"10.244.2.0/24"* ]] || false
}

@test "dropped packets: staging stops on Cilium and with one worker" {
  CILIUM=0 run "$DRILL/scripts/stage-guard.sh"
  [ "$status" -eq 1 ]
  [[ "$output" == *"Unset CNI_PROVIDER"* ]] || false
  RUNNING=w1 run "$DRILL/scripts/stage-guard.sh"
  [ "$status" -eq 1 ]
  [[ "$output" == *"AGENTS=2"* ]] || false
}

@test "dropped packets: teardown stops the agent before it takes the chain off every node" {
  run "$DRILL/scripts/unstage-guard.sh"
  assert_success
  for node in cp w1 w2; do assert_called docker "exec $node sh -c"; done
  run awk '/delete daemonset node-guard/ { a = NR } /^docker/ && !b { b = NR } END { exit !(a && a < b) }' "$STUB_LOG"
  assert_success
}
