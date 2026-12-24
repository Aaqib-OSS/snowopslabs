#!/usr/bin/env bats
# SPDX-License-Identifier: Apache-2.0
#
# kubernetes-network-policy grades six rules by sending the calls. A call is
# open when OPEN lists it as caller>target, and everything else is refused. The
# default is the solved lab, and each test opens or closes one call.

load 'helpers/stub'

setup() {
  stub_setup
  DRILL="$(project_root)/scenarios/kubernetes-network-policy"
  export CLUSTER_NAME=lab DNS=0 BANK_UP=0 GONE=''
  export OPEN='
    rules-partner/scraper>web.rules-shop:8080
    rules-shop/web>api:8080
    rules-shop/api>db:5432
    rules-ops/scraper>web.rules-shop:9100
    rules-ops/scraper>api.rules-shop:9100
    rules-ops/scraper>db.rules-shop:9100
    rules-shop/api>172.18.0.7:8443
    rules-shop/api>172.18.0.8:8443'
  stub_script sleep <<<'exit 0'
  stub_script kubectl <<'STUB'
case "$*" in
  *"{.data.retired-ip}"*) printf 172.18.0.9 ;;
  *"{.data.bank-servers}"*) printf '172.18.0.7 172.18.0.8' ;;
  *"wait --for=condition=Ready"*) [ "$GONE" != new-pod ] ;;
  *"{.status.podIP}"*) printf 10.42.0.99 ;;
  *nslookup*) exit "$DNS" ;;
  *"http://localhost:1/"*) [ "$GONE" = scraper ] || printf 000; exit 7 ;;
  *"get nodes"*) printf 'lab-worker 172.18.0.3 fc00::3' ;;
  *"get networkpolicies -o name"*) printf 'networkpolicy/default-deny\nnetworkpolicy/ops-metrics\n' ;;
  *" exec "*)
    caller=$(printf '%s' "$*" | sed 's|-n \([^ ]*\) exec \(deploy/\)*\([^ ]*\).*|\1/\3|; s|/probe-.*|/new-pod|')
    target=$(printf '%s' "$*" | sed 's|.*http://\([^/]*\)/hostname|\1|')
    [ "${caller#*/}" != "$GONE" ] || exit 1
    case "$OPEN" in *"$caller>$target"*) printf 200 ;; *) printf 000; exit 28 ;; esac ;;
esac
STUB
  stub_script docker <<'STUB'
case "$*" in
  "exec lab-bank-1 "*) exit "$BANK_UP" ;;
  "network inspect"*) printf 'fc00::/64\n172.18.0.0/16\n' ;;
  "inspect -f {{range"*) printf 'other 10.0.0.2\nk3d-lab 172.18.0.3\n' ;;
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

# plus <caller>target> opens one more call, and less closes one.
plus() { printf '%s\n%s' "$OPEN" "$1"; }
less() { printf '%s\n' "$OPEN" | grep -vF "$1"; }

@test "policies: the solved lab passes all five checks" {
  for check in closed-unless-listed customers-reach-web orders-flow only-the-scraper bank-without-the-retired; do
    run "$DRILL/checks/$check.sh"
    assert_success
  done
}

@test "policies: a namespace closed in one direction, or without DNS, fails" {
  OPEN=$(plus 'rules-shop/new-pod>172.18.0.7:8443') refused closed-unless-listed "calls a server outside the cluster"
  OPEN=$(plus 'rules-partner/scraper>10.42.0.99:8080') refused closed-unless-listed "should be refused"
  OPEN=$(plus 'rules-ops/toolbox>10.42.0.99:8080') refused closed-unless-listed "toolbox in rules-ops"
  DNS=1 refused closed-unless-listed "cannot look up a name"
}

@test "policies: customers get web on one port, and nothing else" {
  OPEN=$(less 'web.rules-shop:8080') refused customers-reach-web "should work"
  OPEN=$(plus 'rules-partner/scraper>web.rules-shop:9100') refused customers-reach-web "Name the port"
  OPEN=$(plus 'rules-partner/scraper>api.rules-shop:8080') refused customers-reach-web "for web only"
}

@test "policies: an order goes one way, and no step is skipped" {
  OPEN=$(less '>api:8080') refused orders-flow "a rule at each end"
  OPEN=$(less '>db:5432') refused orders-flow "a rule at each end"
  OPEN=$(plus 'rules-shop/web>db:5432') refused orders-flow "Only api may call db"
  OPEN=$(plus 'rules-shop/db>api:8080') refused orders-flow "db answers calls"
  OPEN=$(plus 'rules-shop/api>web:8080') refused orders-flow "not web"
}

@test "policies: only the ops team's scraper reads metrics, on one port" {
  OPEN=$(less '>db.rules-shop:9100') refused only-the-scraper "should work"
  OPEN=$(plus 'rules-ops/toolbox>db.rules-shop:5432') refused only-the-scraper "each dash is a way in"
  OPEN=$(plus 'rules-ops/toolbox>db.rules-shop:9100') refused only-the-scraper "one item of from"
  OPEN=$(plus 'rules-ops/scraper>db.rules-shop:5432') refused only-the-scraper "names no port"
  OPEN=$(plus 'rules-partner/scraper>db.rules-shop:9100') refused only-the-scraper "whose pod it is"
}

@test "policies: api reaches the whole bank less the retired server, and web none of it" {
  OPEN=$(less '172.18.0.8:8443') refused bank-without-the-retired "172.18.0.8:8443 should work"
  OPEN=$(plus 'rules-shop/api>172.18.0.9:8443') refused bank-without-the-retired "with except"
  OPEN=$(plus 'rules-shop/web>172.18.0.7:8443') refused bank-without-the-retired "Only api"
}

@test "policies: a caller or a bank that is not there grades nothing" {
  GONE=new-pod refused closed-unless-listed "nothing was tested"
  GONE=scraper refused closed-unless-listed "nothing was tested"
  GONE=toolbox refused closed-unless-listed "nothing was tested"
  GONE=scraper refused customers-reach-web "nothing was tested"
  GONE=web refused orders-flow "nothing was tested"
  GONE=toolbox refused only-the-scraper "nothing was tested"
  GONE=api refused bank-without-the-retired "nothing was tested"
  BANK_UP=1 refused bank-without-the-retired "nothing was tested"
}

@test "policies stage: the bank joins the nodes' network, and earlier answers go" {
  run "$DRILL/scripts/stage-rules.sh"
  assert_success
  assert_called docker "--name lab-bank-retired"
  assert_called docker "--network k3d-lab"
  # The rules are several lines of one argument, so the call spans lines too.
  grep -q -- "--from-literal=bank-network=172.18.0.0/16" "$STUB_LOG"
  assert_called kubectl "delete networkpolicy/default-deny"
  refute_called kubectl "delete networkpolicy/ops-metrics"
}

@test "policies unstage: only this lab's bank goes" {
  run "$DRILL/scripts/unstage-rules.sh"
  assert_success
  assert_called docker "rm -f lab-bank-1 lab-bank-2 lab-bank-retired"
}

@test "policies table: a line for each caller, with what it reaches" {
  # The stub runs the script the pod is given, with curl answering for db only.
  stub_script kubectl <<'STUB'
case "$*" in
  *"{.data.retired-ip}"*) printf 172.18.0.9 ;;
  *"{.data.bank-servers}"*) printf '172.18.0.7 172.18.0.8' ;;
  *"deploy/toolbox"*) exit 1 ;;
  *" exec "*) shift 7; "$@" ;;
esac
STUB
  stub_script curl <<<'case "$*" in *"http://db.rules-shop:5432/"*) exit 0 ;; *) exit 28 ;; esac'
  run "$DRILL/scripts/who-reaches-whom.sh"
  assert_success
  [[ "$output" =~ rules-shop\ web\ +-\ +-\ +\.\ +\.\ +yes\ +\. ]] || false
  [[ "$output" =~ rules-shop\ db\ +\.\ +\.\ +\.\ +\.\ +-\ +-\ +\. ]] || false
  [[ "$output" == *"rules-ops toolbox       no pod to call from"* ]] || false
}
