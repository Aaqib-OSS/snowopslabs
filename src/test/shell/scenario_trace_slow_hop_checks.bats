#!/usr/bin/env bats
# SPDX-License-Identifier: Apache-2.0
#
# trace-slow-hop grades tracing by placing orders and asking Jaeger for them.
# The defaults are the solved lab.

load 'helpers/stub'

setup() {
  stub_setup
  DRILL="$(project_root)/scenarios/trace-slow-hop"
  export SHOP=open TOOK=0.41 PART='"checkout", "cart", "pricing", "tax", "rates", "shipping"'
  export TRACED='1 2 3 4 5' SPANS='checkout cart pricing tax rates shipping' JAEGER_UP=yes
  export ORDERS="$BATS_TEST_TMPDIR/orders"
  export MESH=$'data:\n  mesh: |-\n    defaultConfig:\n      x: y\n  meshNetworks: z'
  export REPLACED="$BATS_TEST_TMPDIR/replaced"
  : >"$ORDERS"
  stub_script sleep <<<'exit 0'
  stub_script kubectl <<'STUB'
case "$*" in
  *"python3 -c"*)
    [ "$TOOK" != NONE ] || exit 1
    printf '%s\n' "$*" | grep -o '/order/probe-[0-9-]*' >>"$ORDERS"
    echo "$TOOK [$PART]" ;;
  *"date -u"*) [ "$TOOK" != NONE ] || exit 1; echo 2026-01-01T00:00:00Z ;;
  *"api/v3/services"*) [ "$JAEGER_UP" = yes ] || exit 1; echo '{"services":[]}' ;;
  *"api/v3/traces?"*) for n in $TRACED; do sed -n "s|\(.*-$n\)\$|\"http://checkout:8080\1\"|p" "$ORDERS"; done ;;
  *"api/v3/traces/"*) for s in $SPANS; do printf '{"stringValue":"%s.trace-shop"}' "$s"; done ;;
  *"logs deployment/customers"*) [ "$SHOP" != open ] || printf 'order -> 200\norder -> 200\norder -> 200\n' ;;
  *"replace -f -"*) cat >"$REPLACED" ;;
  *"get configmap istio -o yaml"*) printf '%s\n' "$MESH" ;;
  *"get configmap istio -o jsonpath"*) cat "$REPLACED" ;;
esac
STUB
}

teardown() { stub_teardown; }

refused() {
  run "$DRILL/checks/$1.sh"
  [ "$status" -eq 1 ]
  [[ "$output" == *"$2"* ]] || false
}

@test "tracing: the solved lab passes all three checks" {
  for check in every-order-traced one-trace-per-order orders-fast-again; do
    run "$DRILL/checks/$check.sh"
    assert_success
  done
}

@test "tracing: off, and on for a part of the orders, both fail" {
  TRACED='' refused every-order-traced "none of five orders"
  TRACED='2 4' refused every-order-traced "has 2 of five orders"
  SPANS='' refused one-trace-per-order "no trace of an order"
}

@test "tracing: a trace that stops on the way names what it lacks" {
  SPANS='checkout cart pricing shipping' refused one-trace-per-order "lacks: tax rates."
}

@test "tracing: a slow order fails, and so does a fast one that skips a service" {
  TOOK=1.62 refused orders-fast-again "took 1.62s"
  PART='"checkout", "cart", "pricing", "tax", "shipping"' refused orders-fast-again "rates took no part"
  PART='HTTP Error 502: Bad Gateway' refused orders-fast-again "took no part"
}

@test "tracing: without a customer or without Jaeger nothing is graded" {
  for check in every-order-traced one-trace-per-order orders-fast-again; do
    TOOK=NONE refused "$check" "nothing was tested"
  done
  for check in every-order-traced one-trace-per-order; do
    JAEGER_UP=no refused "$check" "nothing was tested"
  done
}

@test "tracing stage: Jaeger is named in the mesh configuration, and taken out again" {
  run "$DRILL/scripts/stage-tracing.sh"
  assert_success
  grep -A 1 'mesh: |-' "$REPLACED" | grep -q '^    extensionProviders: # trace-slow-hop$'
  grep -q 'service: jaeger.trace-shop.svc.cluster.local' "$REPLACED"
  staged=$(cat "$REPLACED")
  MESH=$staged run "$DRILL/scripts/unstage-tracing.sh"
  assert_success
  [ "$(cat "$REPLACED")" = "$MESH" ]
}

@test "tracing stage: a provider somebody else configured stays" {
  export MESH=$'data:\n  mesh: |-\n    extensionProviders:\n    - name: theirs\n    trustDomain: x'
  run "$DRILL/scripts/stage-tracing.sh"
  assert_success
  [ "$(grep -c 'extensionProviders:' "$REPLACED")" -eq 1 ]
  grep -q 'name: theirs' "$REPLACED"
  grep -q 'name: jaeger # trace-slow-hop' "$REPLACED"
}

@test "tracing stage: a shop that takes no orders stops the activation" {
  SHOP=shut run "$DRILL/scripts/stage-tracing.sh"
  [ "$status" -eq 1 ]
  [[ "$output" == *"takes no orders"* ]] || false
}
