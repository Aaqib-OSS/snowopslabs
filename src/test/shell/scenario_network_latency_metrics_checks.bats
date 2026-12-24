#!/usr/bin/env bats
# SPDX-License-Identifier: Apache-2.0
#
# network-latency-metrics grades the two fixes by real requests, and refuses
# the shortcuts: repairing the link, or opening coupons to everyone. The stage
# must put stock behind the slow link with CoreDNS off it, and teardown must
# leave no delay.

load 'helpers/stub'

setup() {
  stub_setup
  DRILL="$(project_root)/scenarios/network-latency-metrics"
  # The defaults are the solved lab: w2 has the slow link, stock runs on w1.
  export SLOW=w2 STOCK_ON=w1 WORKERS='w1 w2' DNS_ON='cp cp' TOOK=0.004 CODE=200 CHECKOUT=200 OTHER=000
  stub_script sleep <<<'exit 0'
  stub_script kubectl <<'STUB'
say() { [ "$1" = NONE ] && exit 1; printf '%s' "$1"; }
case "$*" in
  *"get nodes"*) printf '%s\n' $WORKERS ;;
  *"for i in 1 2 3 4 5"*) [ "$TOOK" = NONE ] || for t in 0.900 $TOOK $TOOK $TOOK 0.001; do echo "$CODE $t"; done ;;
  *"deploy/checkout"*coupons*) say "$CHECKOUT" ;;
  *"deploy/stock"*coupons*) say "$OTHER" ;;
  *"k8s-app=kube-dns"*) printf '%s\n' $DNS_ON ;;
  *"get pods -l app=stock"*) printf '%s\n' $STOCK_ON ;;
esac
STUB
  stub_script docker <<'STUB'
case "$*" in
  "exec $SLOW tc qdisc show"*) echo "qdisc netem 8001: root refcnt 7 limit 1000 delay 80ms" ;;
  *"tc qdisc show"*) echo "qdisc noqueue 0: root refcnt 2" ;;
  *"tc qdisc replace"*) exit "${NETEM:-0}" ;;
esac
STUB
}

teardown() { stub_teardown; }

refused() {
  run "$DRILL/checks/$1.sh"
  [ "$status" -eq 1 ]
  [[ "$output" == *"$2"* ]] || false
}

@test "latency: the solved lab passes both checks, one slow request aside" {
  for check in stock-fast-again coupons-answer; do
    run "$DRILL/checks/$check.sh"
    assert_success
  done
}

@test "latency: stock still behind the slow link fails" {
  TOOK=0.165 refused stock-fast-again "still takes 0.165s"
  STOCK_ON='w1 w2' refused stock-fast-again "still runs on w2"
}

@test "latency: taking the delay off the link is not a fix" {
  SLOW=none refused stock-fast-again "no node has a slow link"
}

@test "latency: stock that fails, and a checkout that cannot call, fail" {
  CODE=000 refused stock-fast-again "does not answer every request"
  TOOK=NONE refused stock-fast-again "nothing was tested"
  CHECKOUT=NONE refused coupons-answer "nothing was tested"
}

@test "latency: coupons closed to checkout or open to others fails" {
  CHECKOUT=000 refused coupons-answer "got 000 instead of 200"
  OTHER=200 refused coupons-answer "stock can call coupons as well"
}

@test "latency stage: the second worker gets the delay after stock is on it" {
  STOCK_ON=w2 SLOW=none run "$DRILL/scripts/stage-slow-link.sh"
  assert_success
  assert_called docker "exec w2 tc qdisc replace dev eth0 root netem delay 80ms"
  refute_called docker "exec w1 tc qdisc replace"
}

@test "latency stage: CoreDNS on the slow worker moves off it before the delay" {
  STOCK_ON=w2 SLOW=none DNS_ON='w2 w2' run "$DRILL/scripts/stage-slow-link.sh"
  assert_success
  assert_called kubectl "^cordon w2"
  restart=$(grep -n 'rollout restart deployment/coredns' "$STUB_LOG" | cut -d: -f1)
  opened=$(grep -n 'uncordon w2' "$STUB_LOG" | tail -1 | cut -d: -f1)
  delay=$(grep -n 'tc qdisc replace' "$STUB_LOG" | cut -d: -f1)
  # Restarted before the delay, and w2 takes pods again for stock.
  [ "$restart" -lt "$opened" ] && [ "$opened" -lt "$delay" ]
}

@test "latency stage: CoreDNS on the other nodes stays where it is" {
  STOCK_ON=w2 SLOW=none DNS_ON='cp w1' run "$DRILL/scripts/stage-slow-link.sh"
  assert_success
  refute_called kubectl "rollout restart deployment/coredns"
  refute_called kubectl "^cordon w2"
}

@test "latency stage: one worker, stock elsewhere and a kernel without netem are refused" {
  WORKERS=w1 run "$DRILL/scripts/stage-slow-link.sh"
  [ "$status" -eq 1 ]
  [[ "$output" == *"AGENTS=2"* ]] || false
  STOCK_ON=w1 SLOW=none run "$DRILL/scripts/stage-slow-link.sh"
  [ "$status" -eq 1 ]
  [[ "$output" == *"stock runs on w1 instead of w2"* ]] || false
  refute_called docker "tc qdisc replace"
  STOCK_ON=w2 NETEM=2 run "$DRILL/scripts/stage-slow-link.sh"
  [ "$status" -eq 1 ]
  [[ "$output" == *"modprobe sch_netem"* ]] || false
}

@test "latency unstage: the delay goes, and every worker takes pods again" {
  run "$DRILL/scripts/unstage-slow-link.sh"
  assert_success
  assert_called docker "exec w2 tc qdisc del dev eth0 root"
  refute_called docker "exec w1 tc qdisc del"
  assert_called kubectl "uncordon w1"
  assert_called kubectl "uncordon w2"
}
