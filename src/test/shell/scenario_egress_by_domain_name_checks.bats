#!/usr/bin/env bats
# SPDX-License-Identifier: Apache-2.0
#
# egress-by-domain-name grades a policy by name against a provider that keeps
# moving. Each check runs against the solved lab, each rule that is too wide or
# too narrow, and a lab where nothing could be tested.

load 'helpers/stub'

setup() {
  stub_setup
  DRILL="$(project_root)/scenarios/egress-by-domain-name"
  # The defaults are the solved lab. NONE stands for a pod that is gone.
  export CLUSTER_NAME=lab LEDGER=200 API=200 EU=200 US=200 TRACKER=000 TRACKER_IP=000 TRACKER_UP=200
  export GOOD_LOOKUP=NOERROR BAD_LOOKUP=REFUSED PROVIDER_UP=0 MOVED="$BATS_TEST_TMPDIR/moved"
  export COREFILE=$'.:53 {\n    forward . /etc/resolv.conf\n}'
  export WRITTEN="$BATS_TEST_TMPDIR/corefile"
  stub_script sleep <<<'exit 0'
  stub_script kubectl <<'STUB'
say() { [ "$1" = NONE ] && exit 1; printf '%s' "$1"; }
case "$*" in
  *"--resolve"*) say "$TRACKER_IP" ;;
  *"http://ledger"*) say "$LEDGER" ;;
  *"http://api.payhub"*) # API_AFTER_MOVE answers from the second move on
    if [ "$(wc -l <"$MOVED")" -ge 2 ]; then say "${API_AFTER_MOVE-$API}"; else say "$API"; fi ;;
  *"http://eu.receipts"*) say "$EU" ;;
  *"http://us.receipts"*) say "$US" ;;
  *"http://collect.tracker"*) say "$TRACKER" ;;
  *"dig "*"api.payhub.example"*) echo ";; ->>HEADER<<- opcode: QUERY, status: $GOOD_LOOKUP, id: 1" ;;
  *"dig "*"tracker.example"*) [ -z "$BAD_LOOKUP" ] || echo ";; ->>HEADER<<- opcode: QUERY, status: $BAD_LOOKUP, id: 1" ;;
  *"get configmap coredns"*) printf '%s' "$COREFILE" ;;
  *"create configmap coredns"*) cat >"$WRITTEN" ;;
esac
STUB
  stub_script docker <<'STUB'
case "$*" in
  "exec lab-provider true") exit "$PROVIDER_UP" ;;
  *"/work/move"*) echo x >>"$MOVED" ;;
  *"awk -v n="*) printf 172.18.254.6 ;;
  *"curl "*) printf '%s' "$TRACKER_UP" ;;
  "network inspect"*) printf 'fc00::/64\n%s\n' "${SUBNET:-172.18.0.0/16}" ;;
  "inspect"*) printf 172.18.0.9 ;;
esac
STUB
}

teardown() { stub_teardown; }

refused() {
  run "$DRILL/checks/$1.sh"
  [ "$status" -eq 1 ]
  [[ "$output" == *"$2"* ]] || false
}

@test "egress by name: the solved lab passes all four checks, over three moves" {
  for check in payments-follow-the-name receipts-every-region tracker-cut-off lookups-limited; do
    run "$DRILL/checks/$check.sh"
    assert_success
  done
  [ "$(wc -l <"$MOVED")" -eq 3 ]
}

@test "egress by name: a rule for today's address fails once the provider moves" {
  API_AFTER_MOVE=000 refused payments-follow-the-name "checkout got 000 instead of 200"
}

@test "egress by name: a policy that forgets the ledger or the lookup fails" {
  LEDGER=000 refused payments-follow-the-name "call to its ledger got 000"
  API=000 refused payments-follow-the-name "Allow the name"
}

@test "egress by name: one region instead of the pattern fails" {
  US=000 refused receipts-every-region "us.receipts.payhub.example got 000"
}

@test "egress by name: the tracker reachable by name or by address fails" {
  TRACKER=200 refused tracker-cut-off "still reaches collect.tracker.example"
  TRACKER_IP=200 refused tracker-cut-off "at its address 172.18.254.6"
}

@test "egress by name: a tracker that is down proves nothing" {
  TRACKER_UP=000 refused tracker-cut-off "a refusal proves nothing"
}

@test "egress by name: a lookup of any name fails, and so does a DNS that answers nothing" {
  BAD_LOOKUP=NXDOMAIN refused lookups-limited "inside a lookup"
  GOOD_LOOKUP=REFUSED refused lookups-limited "a refused one proves nothing"
}

@test "egress by name: no pod and no provider fail instead of passing" {
  TRACKER=NONE refused tracker-cut-off "nothing was tested"
  export PROVIDER_UP=1
  for check in payments-follow-the-name receipts-every-region tracker-cut-off; do
    refused "$check" "nothing was tested"
  done
}

@test "egress by name stage: the provider's domains join the cluster's DNS once, however often it runs" {
  run "$DRILL/scripts/stage-provider.sh"
  assert_success
  assert_called docker "/work/provider.sh 172.18.254."
  grep -q "forward . 172.18.0.9" "$WRITTEN"
  COREFILE=$(cat "$WRITTEN") run "$DRILL/scripts/stage-provider.sh"
  assert_success
  [ "$(grep -c "payhub.example:53" "$WRITTEN")" -eq 1 ]
  grep -q "forward . /etc/resolv.conf" "$WRITTEN"
}

@test "egress by name stage: a network without room for the provider's block is refused before anything starts" {
  SUBNET=172.18.0.0/24 run "$DRILL/scripts/stage-provider.sh"
  [ "$status" -eq 1 ]
  [[ "$output" == *"too small"* ]] || false
  refute_called docker "create"
}

@test "egress by name unstage: the domains go and the rest of the DNS configuration stays" {
  run "$DRILL/scripts/stage-provider.sh"
  assert_success
  COREFILE=$(cat "$WRITTEN") run "$DRILL/scripts/unstage-provider.sh"
  assert_success
  assert_called docker "rm -f lab-provider"
  grep -q "forward . /etc/resolv.conf" "$WRITTEN"
  ! grep -q "payhub" "$WRITTEN" || false
}

@test "egress by name unstage: a DNS configuration it did not change is left alone" {
  run "$DRILL/scripts/unstage-provider.sh"
  assert_success
  refute_called kubectl "create configmap coredns"
}
