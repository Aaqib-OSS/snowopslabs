#!/usr/bin/env bats
# SPDX-License-Identifier: Apache-2.0
#
# cluster-edge-routing grades both directions from outside the cluster: what
# the partner and the router answer. Each check runs against the solved lab,
# each shortcut, and an outside that does not answer.

load 'helpers/stub'

setup() {
  stub_setup
  ROOT="$(project_root)"
  DRILL="$ROOT/scenarios/cluster-edge-routing"
  export CLUSTER_NAME=lab
  # The defaults are the solved lab: checkout and catalog run on 172.18.0.3,
  # the partner allows 172.18.0.4, the router is 172.18.0.9.
  export URL=http://172.18.0.8:8080/ ALLOWED=172.18.0.4 CHECKOUT_HOST=172.18.0.3
  export CHECKOUT_GETS='welcome 172.18.0.4' CATALOG_GETS='172.18.0.3 is not on the allow list'
  export LB_IP=192.0.2.17 POLICY=Local CATALOG_HOSTS=172.18.0.3 ROUTER_UP=0 ROUTER_IP=172.18.0.9
  export SEEN=172.18.0.9:41234
  export ROUTES=$'Routing entry for 192.0.2.17/32\n  Known via "bgp", distance 20, metric 0, best\n  * 172.18.0.3, via eth0, weight 1'
  stub_script kubectl <<'STUB'
case "$*" in
  *"{.data.partner-url}"*) printf '%s' "$URL" ;;
  *"{.data.partner-allows}"*) printf '%s' "$ALLOWED" ;;
  *"pod -l app=checkout"*) printf '%s' "$CHECKOUT_HOST" ;;
  *"exec deploy/checkout"*) echo "$CHECKOUT_GETS" ;;
  *"exec deploy/catalog"*) echo "$CATALOG_GETS" ;;
  *"ingress[0].ip"*) printf '%s' "$LB_IP" ;;
  *"externalTrafficPolicy"*) printf '%s' "$POLICY" ;;
  *"pods -l app=catalog"*) printf '%s\n' "$CATALOG_HOSTS" ;;
esac
STUB
  stub_script docker <<'STUB'
case "$*" in
  *"exec lab-edge-router true"*) exit "$ROUTER_UP" ;;
  *"show ip route"*) printf '%s\n' "$ROUTES" ;;
  *"wget"*) printf '%s' "$SEEN" ;;
  "inspect"*) printf '%s' "$ROUTER_IP" ;;
esac
STUB
}

teardown() { stub_teardown; }

@test "edge: the solved lab passes all three checks" {
  for check in partner-lets-checkout-in router-learned-service customer-address-kept; do
    run "$DRILL/checks/$check.sh"
    assert_success
  done
}

@test "edge out: the partner still refusing checkout fails with what it saw" {
  CHECKOUT_GETS='172.18.0.3 is not on the allow list' run "$DRILL/checks/partner-lets-checkout-in.sh"
  [ "$status" -eq 1 ]
  [[ "$output" == *"refused checkout: 172.18.0.3"* ]] || false
}

@test "edge out: a policy without a gateway node drops the traffic, and the check says so" {
  CHECKOUT_GETS='' run "$DRILL/checks/partner-lets-checkout-in.sh"
  [ "$status" -eq 1 ]
  [[ "$output" == *"-L snowops.net/egress"* ]] || false
}

@test "edge out: moving checkout onto the allowed node is not a pass" {
  CHECKOUT_HOST=172.18.0.4 run "$DRILL/checks/partner-lets-checkout-in.sh"
  [ "$status" -eq 1 ]
  [[ "$output" == *"without a gateway"* ]] || false
}

@test "edge out: a policy that takes the whole namespace out fails" {
  CATALOG_GETS='welcome 172.18.0.4' run "$DRILL/checks/partner-lets-checkout-in.sh"
  [ "$status" -eq 1 ]
  [[ "$output" == *"catalog gets in"* ]] || false
  CATALOG_GETS='' run "$DRILL/checks/partner-lets-checkout-in.sh"
  [ "$status" -eq 1 ]
  [[ "$output" == *"reach is not known"* ]] || false
}

@test "edge out: no brief or no pod fails instead of passing" {
  URL='' run "$DRILL/checks/partner-lets-checkout-in.sh"
  [ "$status" -eq 1 ]
  [[ "$output" == *"network brief is missing"* ]] || false
  CHECKOUT_HOST='' run "$DRILL/checks/partner-lets-checkout-in.sh"
  [ "$status" -eq 1 ]
  [[ "$output" == *"no running pod"* ]] || false
}

@test "edge in: no address, no router and no BGP route each fail" {
  LB_IP='' run "$DRILL/checks/router-learned-service.sh"
  [ "$status" -eq 1 ]
  [[ "$output" == *"no external address"* ]] || false
  ROUTER_UP=1 run "$DRILL/checks/router-learned-service.sh"
  [ "$status" -eq 1 ]
  [[ "$output" == *"does not run"* ]] || false
  ROUTES='% Network not in table' run "$DRILL/checks/router-learned-service.sh"
  [ "$status" -eq 1 ]
  [[ "$output" == *"no BGP route"* ]] || false
}

@test "edge in: a static route on the router is not a BGP route" {
  ROUTES=$'  Known via "static", distance 1\n  * 172.18.0.3, via eth0' run "$DRILL/checks/router-learned-service.sh"
  [ "$status" -eq 1 ]
  [[ "$output" == *"no BGP route"* ]] || false
}

@test "edge in: every node announcing the address fails until the policy is Local" {
  ROUTES=$'  Known via "bgp"\n  * 172.18.0.2, via eth0, weight 1\n  * 172.18.0.3, via eth0, weight 1' \
    run "$DRILL/checks/router-learned-service.sh"
  [ "$status" -eq 1 ]
  [[ "$output" == *"172.18.0.2 172.18.0.3 but its pods run on 172.18.0.3"* ]] || false
}

@test "edge in: a node's address instead of the caller's fails" {
  SEEN=172.18.0.2:5555 run "$DRILL/checks/customer-address-kept.sh"
  [ "$status" -eq 1 ]
  [[ "$output" == *"catalog saw 172.18.0.2"* ]] || false
}

@test "edge in: the right address by luck, with the Cluster policy, fails" {
  POLICY=Cluster run "$DRILL/checks/customer-address-kept.sh"
  [ "$status" -eq 1 ]
  [[ "$output" == *"by luck"* ]] || false
}

@test "edge in: no answer and no router fail" {
  SEEN='' run "$DRILL/checks/customer-address-kept.sh"
  [ "$status" -eq 1 ]
  [[ "$output" == *"got no answer"* ]] || false
  ROUTER_IP='' run "$DRILL/checks/customer-address-kept.sh"
  [ "$status" -eq 1 ]
  [[ "$output" == *"does not run"* ]] || false
}

# ── scripts ──────────────────────────────────────────────────────────────────

# outside_docker answers for a network with a router and a partner on it.
outside_docker() {
  stub_script docker <<'STUB'
case "$*" in
  "network inspect"*) printf 'fc00::/64\n172.18.0.0/16\n' ;;
  "inspect"*router*) printf 172.18.0.9 ;;
  "inspect"*partner*) printf 172.18.0.8 ;;
  "cp"*frr.conf*) cp "$3" "$COPIED/frr.conf" ;;
  "cp"*default.conf*) cp "$3" "$COPIED/default.conf" ;;
esac
STUB
}

@test "edge stage: the router listens for the cluster and the partner allows the second worker" {
  export COPIED="$BATS_TEST_TMPDIR"
  outside_docker
  stub_script kubectl <<'STUB'
case "$*" in *"control-plane"*) printf 'lab-worker 172.18.0.3\nlab-worker2 172.18.0.4\n' ;; esac
STUB
  run "$DRILL/scripts/stage-edge.sh"
  assert_success
  grep -q "bgp listen range 172.18.0.0/16 peer-group CLUSTER" "$COPIED/frr.conf"
  grep -q "allow 172.18.0.4;" "$COPIED/default.conf"
  assert_called kubectl "--from-literal=partner-allows=172.18.0.4"
  assert_called kubectl 'patch deployment checkout --type merge -p {"spec":{"template":{"spec":{"nodeSelector":{"kubernetes.io/hostname":"lab-worker"}}}}}'
}

@test "edge stage: one worker is refused before anything starts" {
  export COPIED="$BATS_TEST_TMPDIR"
  outside_docker
  stub_script kubectl <<<"printf 'lab-worker 172.18.0.3\n'"
  run "$DRILL/scripts/stage-edge.sh"
  [ "$status" -eq 1 ]
  [[ "$output" == *"AGENTS=2"* ]] || false
  refute_called docker "create"
}

@test "edge unstage: only this lab's containers and the drill's objects go" {
  run "$DRILL/scripts/unstage-edge.sh"
  assert_success
  assert_called docker "rm -f lab-edge-router lab-edge-partner"
  assert_called kubectl "-l app.kubernetes.io/part-of=cluster-edge-routing"
  assert_called kubectl "label nodes --all snowops.net/egress-"
}
