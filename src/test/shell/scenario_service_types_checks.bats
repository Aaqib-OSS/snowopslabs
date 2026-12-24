#!/usr/bin/env bats
# SPDX-License-Identifier: Apache-2.0
#
# service-types grades five Services by calling each from where its caller
# stands. Each check runs against the solved lab, each wrong Service, and a
# caller that is not there.

load 'helpers/stub'

setup() {
  stub_setup
  DRILL="$(project_root)/scenarios/service-types"
  # The defaults are the solved lab.
  export CLUSTER_NAME=lab TYPE=ClusterIP CATALOG='catalog-a catalog-b' SEARCH0=search-0 SEARCH1=search-1
  export STOCK=stock-a LB_IP=172.18.255.225 WEB=web-a BILLING=billing-system OUTSIDE_UP=0
  export TURN="$BATS_TEST_TMPDIR/turn"
  stub_script kubectl <<'STUB'
case "$*" in
  *"service catalog"*) printf '%s' "$TYPE" ;;
  *"http://catalog/"*) # each call is answered by the next pod in the list
    set -- $CATALOG
    n=$(cat "$TURN" 2>/dev/null || echo 0); echo $((n + 1)) >"$TURN"
    [ $# -eq 0 ] || { shift $((n % $#)); printf '%s' "$1"; } ;;
  *"http://search-0.search"*) printf '%s' "$SEARCH0" ;;
  *"http://search-1.search"*) printf '%s' "$SEARCH1" ;;
  *"http://billing"*) printf '%s' "$BILLING" ;;
  *"get nodes"*) printf 'lab-worker 172.18.0.3\nlab-worker2 172.18.0.4 fc00::4\n' ;;
  *"ingress[0].ip"*) printf '%s' "$LB_IP" ;;
  *"customer-range"*) printf 172.18.255.224/28 ;;
esac
STUB
  stub_script docker <<'STUB'
case "$*" in
  "exec lab-outside true") exit "$OUTSIDE_UP" ;;
  *"172.18.0.4:30080"*) printf '%s' "${STOCK_NODE2-$STOCK}" ;;
  *":30080"*) printf '%s' "$STOCK" ;;
  "run --rm"*) printf '%s' "$WEB" ;;
  "network inspect"*) printf 'fc00::/64\n172.18.0.0/16\n' ;;
  "inspect"*) printf 172.18.0.9 ;;
esac
STUB
}

teardown() { stub_teardown; }

# refused <check> <text> runs the check and wants it to fail saying <text>.
refused() {
  run "$DRILL/checks/$1.sh"
  [ "$status" -eq 1 ]
  [[ "$output" == *"$2"* ]] || false
}

@test "services: the solved lab passes all five checks" {
  for check in catalog-inside-only search-pod-by-name scanner-through-any-node customers-one-address billing-has-a-name; do
    run "$DRILL/checks/$check.sh"
    assert_success
  done
}

@test "services: a missing Service, one that is too open and one that reaches nobody fail for catalog" {
  TYPE='' refused catalog-inside-only "no Service named catalog"
  TYPE=NodePort refused catalog-inside-only "opens it to callers outside"
  CATALOG='' refused catalog-inside-only "no answer from http://catalog"
}

@test "services: a Service that reaches one of two catalog pods fails" {
  CATALOG=catalog-a refused catalog-inside-only "only one catalog pod"
}

@test "services: a search Service that balances instead of naming pods fails" {
  SEARCH0='' refused search-pod-by-name "answered by 'nobody' instead of search-0"
  SEARCH1=search-0 refused search-pod-by-name "answered by 'search-0' instead of search-1"
}

@test "services: every node has to answer the scanner, with stock" {
  STOCK='' refused scanner-through-any-node "172.18.0.3:30080"
  STOCK_NODE2='' refused scanner-through-any-node "node lab-worker2"
  STOCK=web-a refused scanner-through-any-node "answered by web-a"
}

@test "services: customers need an address, from their range, that the network can find" {
  LB_IP='' refused customers-one-address "no external address"
  LB_IP=172.18.255.241 refused customers-one-address "not in the customers' range"
  LB_IP=172.18.0.225 refused customers-one-address "not in the customers' range"
  WEB='' refused customers-one-address "gets 'no answer'"
}

@test "services: billing answered by a pod, or by nobody, fails" {
  BILLING='' refused billing-has-a-name "answered by 'nobody'"
  BILLING=web-a refused billing-has-a-name "answered by 'web-a'"
}

@test "services: without the container outside nothing is graded from there" {
  export OUTSIDE_UP=1
  for check in scanner-through-any-node customers-one-address billing-has-a-name; do
    refused "$check" "nothing was tested"
  done
}

@test "services stage: the customers' range is the last-but-one /28 of the nodes' network" {
  run "$DRILL/scripts/stage-outside.sh"
  assert_success
  assert_called kubectl "--from-literal=customer-range=172.18.255.224/28"
  assert_called kubectl "--from-literal=billing-ip=172.18.0.9"
  assert_called kubectl "delete services,endpointslices --all"
}

@test "services unstage: only this lab's container and the drill's objects go" {
  run "$DRILL/scripts/unstage-outside.sh"
  assert_success
  assert_called docker "rm -f lab-outside"
  assert_called kubectl "-l app.kubernetes.io/part-of=service-types"
}
