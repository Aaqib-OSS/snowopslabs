#!/usr/bin/env bats
# SPDX-License-Identifier: Apache-2.0
#
# cluster-dns-routing asks every CoreDNS pod itself. Each check runs against
# the solved lab, the untouched one, each shortcut, and DNS that is down.

load 'helpers/stub'

setup() {
  stub_setup
  ROOT="$(project_root)"
  DRILL="$ROOT/scenarios/cluster-dns-routing"
  # The defaults are the solved lab.
  export DNS_PODS=$'10.244.0.2\n10.244.0.3' ORDERS_IP=10.96.0.70 CLUSTER_NAME_1=10.96.0.70 CLUSTER_NAME_2=10.96.0.70
  export CORP_1=10.99.0.10 CORP_2=10.99.0.10 CORP_LOG=yes OLD=orders-1 OTHER='' SHORT=orders-1
  export RESOLV=$'search dns-lab.svc.cluster.local\nnameserver 10.96.0.10\noptions ndots:2' ORIGINAL='' COREFILE='.:53 { errors }'
  stub_script kubectl <<'STUB'
case "$*" in
  *"get pods -l k8s-app=kube-dns"*) printf '%s\n' "$DNS_PODS" ;;
  *"get service orders"*) printf '%s' "$ORDERS_IP" ;;
  *"@10.244.0.2 orders.dns-lab"*) printf '%s' "$CLUSTER_NAME_1" ;;
  *"@10.244.0.3 orders.dns-lab"*) printf '%s' "$CLUSTER_NAME_2" ;;
  *"@10.244.0.2 ledger"*) printf '%s' "$CORP_1" ;;
  *"@10.244.0.3 ledger"*) printf '%s' "$CORP_2" ;;
  *"@10.244.0"*" check-"*) [ "$CORP_LOG" = yes ] && printf '%s\n' "$*" | sed 's/.* \(check-[^ ]*\).*/\1/' >>"$SEEN" ;;
  *"logs deploy/corp-dns"*) cat "$SEEN" ;;
  *"http://orders.shop.legacy"*) printf '%s' "$OLD" ;;
  *"other.shop.legacy"*) printf '%s' "$OTHER" ;;
  *"cat /etc/resolv.conf"*) printf '%s\n' "$RESOLV" ;;
  *"http://orders/"*) printf '%s' "$SHORT" ;;
  *"get configmap corefile-original"*"Corefile"*) printf '%s' "$ORIGINAL" ;;
  *"get configmap corefile-original"*) [ -n "$ORIGINAL" ] ;;
  *"get configmap coredns"*) printf '%s' "$COREFILE" ;;
esac
STUB
  export SEEN="$BATS_TEST_TMPDIR/seen"
  : >"$SEEN"
}

teardown() { stub_teardown; }

@test "dns: the solved lab passes all four checks" {
  for check in cluster-names-resolve corp-zone-forwarded old-name-works exporter-asks-once; do
    run "$DRILL/checks/$check.sh"
    assert_success
  done
}

@test "dns health: one CoreDNS pod without an answer, or none at all, fails" {
  CLUSTER_NAME_2='' run "$DRILL/checks/cluster-names-resolve.sh"
  [ "$status" -eq 1 ]
  [[ "$output" == *"10.244.0.3"* ]] || false
  DNS_PODS='' run "$DRILL/checks/cluster-names-resolve.sh"
  [ "$status" -eq 1 ]
  [[ "$output" == *"no CoreDNS pod runs"* ]] || false
}

@test "dns zone: untouched, or reloaded in one pod only, fails" {
  CORP_1='' CORP_2='' run "$DRILL/checks/corp-zone-forwarded.sh"
  [ "$status" -eq 1 ]
  [[ "$output" == *"answers 'nothing'"* ]] || false
  CORP_2='' run "$DRILL/checks/corp-zone-forwarded.sh"
  [ "$status" -eq 1 ]
  [[ "$output" == *"10.244.0.3"* ]] || false
}

@test "dns zone: names listed by hand instead of forwarded fail" {
  CORP_LOG=no run "$DRILL/checks/corp-zone-forwarded.sh"
  [ "$status" -eq 1 ]
  [[ "$output" == *"Forward the zone"* ]] || false
}

@test "dns old name: missing, or rewritten for the whole zone, fails" {
  OLD='' run "$DRILL/checks/old-name-works.sh"
  [ "$status" -eq 1 ]
  [[ "$output" == *"does not resolve"* ]] || false
  OTHER=10.96.0.70 run "$DRILL/checks/old-name-works.sh"
  [ "$status" -eq 1 ]
  [[ "$output" == *"other.shop.legacy leads to orders too"* ]] || false
}

@test "dns ndots: the default, lost search domains and no pod fail" {
  RESOLV='options ndots:5' run "$DRILL/checks/exporter-asks-once.sh"
  [ "$status" -eq 1 ]
  [[ "$output" == *"ndots:5"* ]] || false
  SHORT='' run "$DRILL/checks/exporter-asks-once.sh"
  [ "$status" -eq 1 ]
  [[ "$output" == *"short name"* ]] || false
  RESOLV='' run "$DRILL/checks/exporter-asks-once.sh"
  [ "$status" -eq 1 ]
  [[ "$output" == *"did not answer"* ]] || false
}

@test "dns stage: keeps the original once, and restores it on a second start" {
  run "$DRILL/scripts/stage-corefile.sh"
  assert_success
  assert_called kubectl "create configmap corefile-original --from-literal=Corefile=.:53 { errors }"
  : >"$STUB_LOG"
  ORIGINAL='.:53 { errors }' run "$DRILL/scripts/stage-corefile.sh"
  assert_success
  refute_called kubectl "create configmap corefile-original"
  assert_called kubectl "rollout restart deployment/coredns"
}

@test "dns stage: a cluster without a Corefile is refused" {
  COREFILE='' run "$DRILL/scripts/stage-corefile.sh"
  [ "$status" -eq 1 ]
  [[ "$output" == *"not the CoreDNS this drill edits"* ]] || false
}

@test "dns restore: changes nothing when no original was kept" {
  run "$DRILL/scripts/restore-corefile.sh"
  assert_success
  refute_called kubectl "rollout restart"
}
