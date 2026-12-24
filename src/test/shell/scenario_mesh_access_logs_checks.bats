#!/usr/bin/env bats
# SPDX-License-Identifier: Apache-2.0
#
# mesh-access-logs grades the log by sending a marked request and looking for
# it, and each fix by the call it repairs. The shortcuts, a route without a
# timeout and a mesh without mutual TLS, must fail.

load 'helpers/stub'

setup() {
  stub_setup
  CHECKS="$(project_root)/scenarios/mesh-access-logs/checks"
  # The defaults are the solved mesh. NONE stands for a pod that is gone.
  export BAD=500 GOOD=200 LOGS=bad SEARCH=200 REPORT=200 HUNG=504 INVOICES=200 PLAIN=000
  export SENT="$BATS_TEST_TMPDIR/sent"
  stub_script sleep <<<'exit 0'
  stub_script kubectl <<'STUB'
say() { [ "$1" = NONE ] && exit 1; printf '%s' "$1"; }
case "$*" in
  *"code=500"*) printf '%s\n' "$*" | sed -n 's/.*msg=\(.*\)-bad.*/\1/p' >"$SENT"; say "$BAD" ;;
  *"-good"*) say "$GOOD" ;;
  *"logs deploy/storefront"*) for kind in $LOGS; do echo "[t] \"GET /echo?msg=$(cat "$SENT")-$kind HTTP/1.1\" 500 -"; done ;;
  *"http://search"*) say "$SEARCH" ;;
  *"sleep%201"*) say "$REPORT" ;;
  *"sleep%206"*) say "$HUNG" ;;
  *"-c istio-proxy"*"http://invoices"*) say "$PLAIN" ;;
  *"http://invoices"*) say "$INVOICES" ;;
esac
STUB
}

teardown() { stub_teardown; }

refused() {
  run "$CHECKS/$1.sh"
  [ "$status" -eq 1 ]
  [[ "$output" == *"$2"* ]] || false
}

@test "access logs: the solved mesh passes all four checks" {
  for check in failures-logged search-answers reports-has-time invoices-over-mtls; do
    run "$CHECKS/$check.sh"
    assert_success
  done
}

@test "access logs: no line for the failure fails, and so does a line for every request" {
  LOGS='' refused failures-logged "not in the log of storefront's sidecar"
  LOGS='bad good' refused failures-logged "logs the good requests too"
}

@test "access logs: requests that could not be sent as meant grade nothing" {
  BAD=503 refused failures-logged "nothing was tested"
  GOOD=503 refused failures-logged "nothing was tested"
  BAD=NONE refused failures-logged "nothing was tested"
}

@test "access logs: each call that still fails names its flag" {
  SEARCH=503 refused search-answers "UH means"
  REPORT=504 refused reports-has-time "UT means"
  INVOICES=503 refused invoices-over-mtls "UC means"
}

@test "access logs: a route without a timeout fails" {
  HUNG=200 refused reports-has-time "is not cut off"
}

@test "access logs: turning mutual TLS off is not a fix" {
  PLAIN=200 refused invoices-over-mtls "takes plain text as well"
}
