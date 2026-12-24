#!/usr/bin/env bats
# SPDX-License-Identifier: Apache-2.0
#
# pod-traffic-encryption grades what a capture on the wire holds. Each check
# runs against clear text, encrypted traffic, each way a capture can be empty
# for the wrong reason, and a lab that cannot be captured.

load 'helpers/stub'

setup() {
  stub_setup
  ROOT="$(project_root)"
  CHECKS="$ROOT/scenarios/pod-traffic-encryption/checks"
  # The defaults are the solved lab.
  export CLIENT_NODE=w1 SERVER_NODE=w2 ANSWER='17:00:00 ledger -> 200'
  export COUNTS='packets=120 wireguard=90 marker=0' PHASE=Succeeded RUN_RC=0
  export STATUS=$'Encryption: Wireguard\nInterface: cilium_wg0\n\tNumber of peers: 2'
  export AGENTS=$'cilium-a cp\ncilium-b w1\ncilium-c w2'
  stub_script kubectl <<'STUB'
case "$*" in
  *"get pod -l app=teller"* | *"get pod -l app=backup-agent"*) printf '%s' "$CLIENT_NODE" ;;
  *"get pod -l app=ledger"* | *"get pod -l app=vault"*) printf '%s' "$SERVER_NODE" ;;
  *"logs deploy/"*) echo "$ANSWER" ;;
  *" run wire-"*) exit "$RUN_RC" ;;
  *"{.status.phase}"*) printf '%s' "$PHASE" ;;
  *"logs wire-"*) echo "$COUNTS" ;;
  *"get pods -l k8s-app=cilium"*) printf '%s\n' "$AGENTS" ;;
  *"encrypt status"*) printf '%s\n' "$STATUS" ;;
esac
exit 0
STUB
  stub_command sleep
}

teardown() { stub_teardown; }

@test "encryption: both captures pass when the marker is gone and WireGuard is there" {
  run "$CHECKS/pod-traffic-encrypted.sh"
  assert_success
  run "$CHECKS/node-traffic-encrypted.sh"
  assert_success
  assert_called kubectl "delete pod wire-"
}

@test "encryption: a readable header fails, for pods and for nodes" {
  export COUNTS='packets=120 wireguard=0 marker=8'
  run "$CHECKS/pod-traffic-encrypted.sh"
  [ "$status" -eq 1 ]
  [[ "$output" == *"readable on w1's network (8 times"* ]] || false
  # Pods encrypted, nodes not: WireGuard packets and the node marker together.
  COUNTS='packets=120 wireguard=60 marker=8' run "$CHECKS/node-traffic-encrypted.sh"
  [ "$status" -eq 1 ]
  [[ "$output" == *"nodeEncryption"* ]] || false
}

@test "encryption: no marker and no WireGuard is not a pass" {
  export COUNTS='packets=120 wireguard=0 marker=0'
  for check in pod node; do
    run "$CHECKS/$check-traffic-encrypted.sh"
    [ "$status" -eq 1 ]
    [[ "$output" == *"no WireGuard traffic"* ]] || false
  done
}

@test "encryption: an empty capture proves nothing" {
  for counts in 'packets=0 wireguard=0 marker=0' ''; do
    COUNTS="$counts" run "$CHECKS/pod-traffic-encrypted.sh"
    [ "$status" -eq 1 ]
    [[ "$output" == *"no packets at all"* ]] || false
  done
}

@test "encryption: a client whose calls fail is not taken for a hidden header" {
  ANSWER='17:00:00 ledger -> 000' run "$CHECKS/pod-traffic-encrypted.sh"
  [ "$status" -eq 1 ]
  [[ "$output" == *"calls are not answered"* ]] || false
  refute_called kubectl "run wire-"
}

@test "encryption: both pods on one node, or none running, is not a pass" {
  SERVER_NODE=w1 run "$CHECKS/pod-traffic-encrypted.sh"
  [ "$status" -eq 1 ]
  [[ "$output" == *"same node"* ]] || false
  CLIENT_NODE='' run "$CHECKS/node-traffic-encrypted.sh"
  [ "$status" -eq 1 ]
  [[ "$output" == *"no running pod"* ]] || false
}

@test "encryption: a capture that cannot start or never ends fails" {
  RUN_RC=1 run "$CHECKS/pod-traffic-encrypted.sh"
  [ "$status" -eq 1 ]
  [[ "$output" == *"could not start a capture pod"* ]] || false
  PHASE=Pending run "$CHECKS/pod-traffic-encrypted.sh"
  [ "$status" -eq 1 ]
  [[ "$output" == *"did not finish"* ]] || false
}

@test "encryption peers: every agent with a peer for each other node passes" {
  run "$CHECKS/every-node-has-peers.sh"
  assert_success
  [[ "$output" == *"2 peers"* ]] || false
}

@test "encryption peers: disabled, a missing peer, one node and no agent all fail" {
  STATUS='Encryption: Disabled' run "$CHECKS/every-node-has-peers.sh"
  [ "$status" -eq 1 ]
  [[ "$output" == *"does not run WireGuard"* ]] || false
  STATUS=$'Encryption: Wireguard\nNumber of peers: 1' run "$CHECKS/every-node-has-peers.sh"
  [ "$status" -eq 1 ]
  [[ "$output" == *"has 1 WireGuard peers, not 2"* ]] || false
  AGENTS='cilium-a cp' run "$CHECKS/every-node-has-peers.sh"
  [ "$status" -eq 1 ]
  [[ "$output" == *"one node"* ]] || false
  AGENTS='' run "$CHECKS/every-node-has-peers.sh"
  [ "$status" -eq 1 ]
  [[ "$output" == *"no Cilium agent"* ]] || false
}

@test "encryption restore: reinstalls Cilium only when a run left encryption on" {
  export PROJECT_ROOT="$BATS_TEST_TMPDIR/root"
  mkdir -p "$PROJECT_ROOT/platform/network/cilium"
  printf 'echo reinstalled\n' >"$PROJECT_ROOT/platform/network/cilium/install.sh"
  stub_script helm <<<'echo "$VALUES"'
  VALUES='{"hubble":{}}' run "$ROOT/scenarios/pod-traffic-encryption/scripts/restore-plaintext.sh"
  assert_success
  [[ "$output" != *reinstalled* ]] || false
  VALUES='{"encryption":{"enabled":true}}' run "$ROOT/scenarios/pod-traffic-encryption/scripts/restore-plaintext.sh"
  assert_success
  [[ "$output" == *reinstalled* ]] || false
}
