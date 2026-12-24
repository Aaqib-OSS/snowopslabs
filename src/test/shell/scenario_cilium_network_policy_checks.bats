#!/usr/bin/env bats
# SPDX-License-Identifier: Apache-2.0
#
# cilium-network-policy grades policies by the requests they let through and
# refuse. Each check runs against the open namespace, the solved one, each
# shortcut that gets one half right, and a lab that cannot send a request.

load 'helpers/stub'

setup() {
  stub_setup
  ROOT="$(project_root)"
  CHECKS="$ROOT/scenarios/cilium-network-policy/checks"
  # One HTTP code per call the checks make, named client_method_target. NONE
  # makes the exec print nothing, as when the pod is gone. The defaults are
  # the solved lab.
  export SF_GET=200 SF_DELETE=403 SF_POST=403 SF_ADMIN=403 SF_STOCK=000
  export SS_STOCK=200 SS_ORDERS=000 CR_ORDERS=000 CR_WEB=200
  export PROBE=$'dns=ok\nout=000' PROBE_PHASE=Succeeded PROBE_RC=0
  stub_script kubectl <<'STUB'
say() { [ "$1" = NONE ] && exit 1; printf '%s' "$1"; [ "$1" != 000 ] || exit 28; exit 0; }
case "$*" in
  *"deploy/storefront"*":9090"*) say "$SF_STOCK" ;;
  *"deploy/storefront"*"-X DELETE"*) say "$SF_DELETE" ;;
  *"deploy/storefront"*"-X POST"*) say "$SF_POST" ;;
  *"deploy/storefront"*"/admin"*) say "$SF_ADMIN" ;;
  *"deploy/storefront"*) say "$SF_GET" ;;
  *"deploy/stock-sync"*":9090"*) say "$SS_STOCK" ;;
  *"deploy/stock-sync"*) say "$SS_ORDERS" ;;
  *"deploy/crawler"*"orders.np-shop"*) say "$CR_ORDERS" ;;
  *"deploy/crawler"*) say "$CR_WEB" ;;
  *" run "*) exit "$PROBE_RC" ;;
  *"{.status.phase}"*) printf '%s' "$PROBE_PHASE" ;;
  *" logs "*) printf '%s\n' "$PROBE" ;;
esac
exit 0
STUB
  stub_command sleep
}

teardown() { stub_teardown; }

# open_namespace answers as the lab does before any policy exists.
open_namespace() {
  export SF_DELETE=200 SF_POST=200 SF_ADMIN=200 SF_STOCK=200 SS_ORDERS=200 CR_ORDERS=200
  export PROBE=$'dns=ok\nout=200'
}

# ── closed-by-default ────────────────────────────────────────────────────────

@test "closed: passes when the crawler and an unnamed pod are refused" {
  run "$CHECKS/closed-by-default.sh"
  assert_success
  assert_called kubectl "delete pod np-probe-"
}

@test "closed: fails on the open namespace, naming the crawler" {
  open_namespace
  run "$CHECKS/closed-by-default.sh"
  [ "$status" -eq 1 ]
  [[ "$output" == *"crawler in np-other reached the orders API"* ]] || false
}

@test "closed: a shop where the storefront is refused too does not pass" {
  SF_GET=000 run "$CHECKS/closed-by-default.sh"
  [ "$status" -eq 1 ]
  [[ "$output" == *"a refusal proves nothing"* ]] || false
}

@test "closed: a deny for ingress only fails on the pod that can call out" {
  PROBE=$'dns=ok\nout=200' run "$CHECKS/closed-by-default.sh"
  [ "$status" -eq 1 ]
  [[ "$output" == *"can still reach np-other"* ]] || false
  assert_called kubectl "delete pod np-probe-"
}

@test "closed: a deny that forgot DNS fails and says so" {
  PROBE=$'dns=failed\nout=000' run "$CHECKS/closed-by-default.sh"
  [ "$status" -eq 1 ]
  [[ "$output" == *"port 53"* ]] || false
}

@test "closed: a target that is down is not taken for a refusal" {
  CR_WEB=000 run "$CHECKS/closed-by-default.sh"
  [ "$status" -eq 1 ]
  [[ "$output" == *"does not answer its own namespace"* ]] || false
}

@test "closed: a crawler pod that is gone is not taken for a refusal" {
  CR_ORDERS=NONE run "$CHECKS/closed-by-default.sh"
  [ "$status" -eq 1 ]
  [[ "$output" == *"nothing was tested"* ]] || false
}

@test "closed: a probe pod that cannot start or never ends fails" {
  PROBE_RC=1 run "$CHECKS/closed-by-default.sh"
  [ "$status" -eq 1 ]
  [[ "$output" == *"could not start a probe pod"* ]] || false
  PROBE_PHASE=Pending run "$CHECKS/closed-by-default.sh"
  [ "$status" -eq 1 ]
  [[ "$output" == *"did not finish"* ]] || false
  PROBE="" run "$CHECKS/closed-by-default.sh"
  [ "$status" -eq 1 ]
  [[ "$output" == *"gave no answer"* ]] || false
}

# ── storefront-reads-only ────────────────────────────────────────────────────

@test "storefront: passes when only GET /orders gets through" {
  run "$CHECKS/storefront-reads-only.sh"
  assert_success
}

@test "storefront: fails on the open namespace" {
  open_namespace
  run "$CHECKS/storefront-reads-only.sh"
  [ "$status" -eq 1 ]
  [[ "$output" == *"DELETE /orders/1 got 200"* ]] || false
}

@test "storefront: a rule for the method that leaves every path open fails" {
  SF_ADMIN=200 run "$CHECKS/storefront-reads-only.sh"
  [ "$status" -eq 1 ]
  [[ "$output" == *"GET /admin got 200"* ]] || false
}

@test "storefront: a storefront that is cut off fails on its own call" {
  SF_GET=000 SF_DELETE=000 run "$CHECKS/storefront-reads-only.sh"
  [ "$status" -eq 1 ]
  [[ "$output" == *"GET /orders got 000"* ]] || false
}

@test "storefront: no pod to ask from fails" {
  SF_GET=NONE run "$CHECKS/storefront-reads-only.sh"
  [ "$status" -eq 1 ]
  [[ "$output" == *"nothing was tested"* ]] || false
}

# ── stock-sync-restored ──────────────────────────────────────────────────────

@test "stock sync: passes when it reads its feed and nothing else" {
  run "$CHECKS/stock-sync-restored.sh"
  assert_success
}

@test "stock sync: a 403 on the orders API is a refusal too" {
  SS_ORDERS=403 run "$CHECKS/stock-sync-restored.sh"
  assert_success
}

@test "stock sync: fails on the open namespace, where it works for the wrong reason" {
  open_namespace
  run "$CHECKS/stock-sync-restored.sh"
  [ "$status" -eq 1 ]
  [[ "$output" == *"storefront can reach the stock feed too"* ]] || false
}

@test "stock sync: fails while the default deny still drops it, pointing at Hubble" {
  SS_STOCK=000 run "$CHECKS/stock-sync-restored.sh"
  [ "$status" -eq 1 ]
  [[ "$output" == *"--verdict DROPPED"* ]] || false
}

@test "stock sync: a rule that opens every port to it fails" {
  SS_ORDERS=200 run "$CHECKS/stock-sync-restored.sh"
  [ "$status" -eq 1 ]
  [[ "$output" == *"port 9090 only"* ]] || false
}

@test "stock sync: no pod to ask from fails" {
  SS_STOCK=NONE run "$CHECKS/stock-sync-restored.sh"
  [ "$status" -eq 1 ]
  [[ "$output" == *"nothing was tested"* ]] || false
}

# ── scripts ──────────────────────────────────────────────────────────────────

@test "staging and teardown remove only the shop's policies" {
  run "$ROOT/scenarios/cilium-network-policy/scripts/stage-clean-policies.sh"
  assert_success
  run "$ROOT/scenarios/cilium-network-policy/scripts/unstage-policies.sh"
  assert_success
  assert_call_count kubectl 2 "-n np-shop delete ciliumnetworkpolicies,networkpolicies --all"
}
