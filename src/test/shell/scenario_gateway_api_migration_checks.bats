#!/usr/bin/env bats
# SPDX-License-Identifier: Apache-2.0
#
# gateway-api-migration grades the Gateway by asking it: a request for the shop
# host and path, a TLS handshake that trusts only the lab CA, a measured 80/20
# split, a route into another namespace, and an empty Ingress list. Each check
# runs against the solved lab, the lab before the work, each shortcut that fakes
# the result, and a cluster that cannot answer.

load 'helpers/stub'

setup() {
  stub_setup
  ROOT="$(project_root)"
  CHECKS="$ROOT/scenarios/gateway-api-migration/checks"
  export DOMAIN_SUFFIX=snowops.localhost
  export PROBE_SCRIPT="$BATS_TEST_TMPDIR/probe-script"
  # A scripted kubectl. SVC_IP is the Envoy Service's address (empty: no
  # Service). PROBE_RC is the exit status of creating the curl pod,
  # PROBE_PHASE the phase it reaches and PROBE_OUT its log. REFS, OPS_SVC,
  # RESOLVED and INGRESSES are what the cluster holds. A variable set to FAIL
  # makes that read fail, as an unreachable API would. The probe pod's
  # whole command goes to PROBE_SCRIPT, since the call log keeps one line.
  stub_script kubectl <<'STUB'
case "$*" in
  *" run "*)
    printf '%s\n' "$*" >"$PROBE_SCRIPT"
    exit "${PROBE_RC:-0}"
    ;;
  *"{.status.phase}"*)
    printf '%s' "${PROBE_PHASE:-Succeeded}"
    ;;
  *" logs "*)
    printf '%s\n' "${PROBE_OUT-}"
    ;;
  *"get svc -l"*)
    [ "${SVC_IP-10.0.0.9}" = FAIL ] && exit 1
    printf '%s' "${SVC_IP-10.0.0.9}"
    ;;
  *"get secret lab-ca-secret"*)
    [ "${CA-Q0E=}" = FAIL ] && exit 1
    printf '%s' "${CA-Q0E=}"
    ;;
  *"get service ops-report"*)
    [ "${OPS_SVC:-yes}" = yes ] || exit 1
    ;;
  *"spec.rules"*)
    [ "${REFS-set}" = FAIL ] && exit 1
    [ "${REFS-set}" = set ] && printf 'shop-v1 \nops-report gw-ops\n' || printf '%s\n' "$REFS"
    ;;
  *"ResolvedRefs"*)
    [ "${RESOLVED-set}" = FAIL ] && exit 1
    [ "${RESOLVED-set}" = set ] && printf 'True ResolvedRefs\nTrue ResolvedRefs\n' || printf '%s' "$RESOLVED"
    ;;
  *"get ingress"*)
    [ "${INGRESSES-}" = FAIL ] && exit 1
    printf '%s' "${INGRESSES-}"
    ;;
esac
exit 0
STUB
}

teardown() { stub_teardown; }

# versions <version> <count>... prints one answer line per request, the way the
# probe pod does.
versions() {
  while [ $# -gt 0 ]; do
    i=0
    while [ "$i" -lt "$2" ]; do
      echo "ver=$1"
      i=$((i + 1))
    done
    shift 2
  done
}

# ── route-serves-host-and-path ───────────────────────────────────────────────

ROUTE_OK=$'route=200\nbody={"version":"v1"}\nother=404'

@test "route: the Gateway serves the shop host and path and refuses another host" {
  PROBE_OUT="$ROUTE_OK" run "$CHECKS/route-serves-host-and-path.sh"
  [ "$status" -eq 0 ]
  [[ "$output" == *"serves GET /shop/version for shop.snowops.localhost"* ]] || false
  assert_called kubectl "-l gateway.envoyproxy.io/owning-gateway-name=shop"
}

@test "route: asks the Gateway's own Service, never the ingress controller" {
  PROBE_OUT="$ROUTE_OK" SVC_IP=10.9.8.7 run "$CHECKS/route-serves-host-and-path.sh"
  [ "$status" -eq 0 ]
  assert_called kubectl "http://10.9.8.7/shop/version"
  refute_called kubectl "traefik"
}

@test "route: no Gateway Service, as the lab is activated, fails with the apply command" {
  SVC_IP="" run "$CHECKS/route-serves-host-and-path.sh"
  [ "$status" -eq 1 ]
  [[ "$output" == *"no Envoy Service serves Gateway shop"* ]] || false
  [[ "$output" == *"manifests/gateway.yaml"* ]] || false
}

@test "route: a Gateway without the route answers 404 and fails" {
  PROBE_OUT=$'route=404\nbody=404 page not found\nother=404' run "$CHECKS/route-serves-host-and-path.sh"
  [ "$status" -eq 1 ]
  [[ "$output" == *"answered 404"* ]] || false
}

@test "route: nothing listening on the Gateway fails" {
  PROBE_OUT=$'route=000\nbody=\nother=000' run "$CHECKS/route-serves-host-and-path.sh"
  [ "$status" -eq 1 ]
  [[ "$output" == *"nothing answered"* ]] || false
}

@test "route: a backend that does not resolve (500) fails" {
  PROBE_OUT=$'route=500\nbody=\nother=404' run "$CHECKS/route-serves-host-and-path.sh"
  [ "$status" -eq 1 ]
  [[ "$output" == *"answered 500"* ]] || false
}

@test "route: a 200 that is not the app's /version fails, naming the rewrite" {
  PROBE_OUT=$'route=200\nbody=<html>welcome</html>\nother=404' run "$CHECKS/route-serves-host-and-path.sh"
  [ "$status" -eq 1 ]
  [[ "$output" == *"URLRewrite"* ]] || false
}

@test "route: a route that answers every host fails" {
  PROBE_OUT=$'route=200\nbody={"version":"v1"}\nother=200' run "$CHECKS/route-serves-host-and-path.sh"
  [ "$status" -eq 1 ]
  [[ "$output" == *"other.invalid"* ]] || false
}

@test "route: a probe pod that cannot run is a failure, never a pass" {
  PROBE_RC=1 PROBE_OUT="" run "$CHECKS/route-serves-host-and-path.sh"
  [ "$status" -eq 1 ]
  [[ "$output" == *"probe pod gave no answer"* ]] || false
}

@test "route: the probe's answers are read from its finished log, once" {
  PROBE_OUT="$ROUTE_OK" run "$CHECKS/route-serves-host-and-path.sh"
  [ "$status" -eq 0 ]
  assert_called kubectl "logs gw-probe-"
  refute_called kubectl " -i "
  assert_called kubectl "delete pod gw-probe-"
}

@test "route: a probe pod that ends Failed is a failure, never a pass" {
  PROBE_PHASE=Failed PROBE_OUT="$ROUTE_OK" run "$CHECKS/route-serves-host-and-path.sh"
  [ "$status" -eq 1 ]
  [[ "$output" == *"probe pod gave no answer"* ]] || false
}

@test "route: a probe pod that never finishes is a failure, never a pass" {
  PROBE_TIMEOUT=1 PROBE_PHASE=Pending PROBE_OUT="$ROUTE_OK" run "$CHECKS/route-serves-host-and-path.sh"
  [ "$status" -eq 1 ]
  [[ "$output" == *"probe pod gave no answer"* ]] || false
  assert_called kubectl "delete pod gw-probe-"
}

@test "route: a cluster that cannot list Services fails" {
  SVC_IP=FAIL run "$CHECKS/route-serves-host-and-path.sh"
  [ "$status" -eq 1 ]
}

# ── tls-listener-serves-lab-cert ─────────────────────────────────────────────

@test "tls: a certificate the lab CA signed for the shop name passes" {
  PROBE_OUT=$'code=200\nexit=0\nbody={"version":"v1"}' run "$CHECKS/tls-listener-serves-lab-cert.sh"
  [ "$status" -eq 0 ]
  [[ "$output" == *"https://shop.snowops.localhost/shop/version"* ]] || false
  grep -qF -- "--resolve 'shop.snowops.localhost:443:10.0.0.9'" "$PROBE_SCRIPT"
}

@test "tls: no HTTPS listener (connection refused) fails with the apply command" {
  PROBE_OUT=$'code=000\nexit=7\nbody=' run "$CHECKS/tls-listener-serves-lab-cert.sh"
  [ "$status" -eq 1 ]
  [[ "$output" == *"manifests/gateway-tls.yaml"* ]] || false
}

@test "tls: a certificate the lab CA did not sign fails" {
  PROBE_OUT=$'code=000\nexit=60\nbody=' run "$CHECKS/tls-listener-serves-lab-cert.sh"
  [ "$status" -eq 1 ]
  [[ "$output" == *"not valid for shop.snowops.localhost under the lab CA"* ]] || false
}

@test "tls: a handshake that fails (no certificate configured) fails" {
  PROBE_OUT=$'code=000\nexit=35\nbody=' run "$CHECKS/tls-listener-serves-lab-cert.sh"
  [ "$status" -eq 1 ]
}

@test "tls: a listener that handshakes but routes nowhere fails" {
  PROBE_OUT=$'code=404\nexit=0\nbody=' run "$CHECKS/tls-listener-serves-lab-cert.sh"
  [ "$status" -eq 1 ]
  [[ "$output" == *"answered 404 over HTTPS"* ]] || false
}

@test "tls: a lab without the CA secret fails and says how to install it" {
  CA="" run "$CHECKS/tls-listener-serves-lab-cert.sh"
  [ "$status" -eq 1 ]
  [[ "$output" == *"labctl platform up security/tls/cert-manager"* ]] || false
  refute_called kubectl " run "
}

@test "tls: no Gateway Service fails" {
  SVC_IP="" run "$CHECKS/tls-listener-serves-lab-cert.sh"
  [ "$status" -eq 1 ]
}

@test "tls: a probe pod that cannot run is a failure" {
  PROBE_RC=1 PROBE_OUT="" run "$CHECKS/tls-listener-serves-lab-cert.sh"
  [ "$status" -eq 1 ]
  [[ "$output" == *"probe pod gave no answer"* ]] || false
}

# ── canary-split-measured ────────────────────────────────────────────────────

@test "canary-split-measured: a probe still running at the timeout reports the requests that did not arrive" {
  PROBE_TIMEOUT=1 PROBE_PHASE=Running PROBE_OUT="$(versions v1 40 v2 10)" run "$CHECKS/canary-split-measured.sh"
  [ "$status" -eq 1 ]
  [[ "$output" == *"only 50 of 200 requests reached v1 or v2"* ]] || false
  [[ "$output" != *"gave no answers"* ]] || false
}

@test "split: an 80/20 route measured at 160 and 40 passes" {
  PROBE_OUT="$(versions v1 160 v2 40)" run "$CHECKS/canary-split-measured.sh"
  [ "$status" -eq 0 ]
  [[ "$output" == *"v1 served 160 and v2 served 40 of 200"* ]] || false
}

@test "split: the edges of the band pass and one request beyond them fails" {
  PROBE_OUT="$(versions v1 180 v2 20)" run "$CHECKS/canary-split-measured.sh"
  [ "$status" -eq 0 ]
  PROBE_OUT="$(versions v1 140 v2 60)" run "$CHECKS/canary-split-measured.sh"
  [ "$status" -eq 0 ]
  PROBE_OUT="$(versions v1 181 v2 19)" run "$CHECKS/canary-split-measured.sh"
  [ "$status" -eq 1 ]
  PROBE_OUT="$(versions v1 139 v2 61)" run "$CHECKS/canary-split-measured.sh"
  [ "$status" -eq 1 ]
}

@test "split: a route that sends everything to v1 (the work not done, or 100/0) fails" {
  PROBE_OUT="$(versions v1 200)" run "$CHECKS/canary-split-measured.sh"
  [ "$status" -eq 1 ]
  [[ "$output" == *"v2 served 0 of 200"* ]] || false
  [[ "$output" == *"manifests/canary-route.yaml"* ]] || false
}

@test "split: an even 50/50 route fails" {
  PROBE_OUT="$(versions v1 100 v2 100)" run "$CHECKS/canary-split-measured.sh"
  [ "$status" -eq 1 ]
}

@test "split: a route that sends everything to v2 fails" {
  PROBE_OUT="$(versions v2 200)" run "$CHECKS/canary-split-measured.sh"
  [ "$status" -eq 1 ]
}

@test "split: a route that fails a quarter of its requests fails even at 80/20" {
  PROBE_OUT="$(versions v1 120 v2 30 none 50)" run "$CHECKS/canary-split-measured.sh"
  [ "$status" -eq 1 ]
  [[ "$output" == *"only 150 of 200"* ]] || false
}

@test "split: a probe pod that cannot run fails instead of measuring nothing" {
  PROBE_RC=1 PROBE_OUT="" run "$CHECKS/canary-split-measured.sh"
  [ "$status" -eq 1 ]
  [[ "$output" == *"could not be measured"* ]] || false
}

@test "split: no Gateway Service fails" {
  SVC_IP="" run "$CHECKS/canary-split-measured.sh"
  [ "$status" -eq 1 ]
}

# ── cross-namespace-route-needs-grant ────────────────────────────────────────

OPS_OK=$'code=200\nbody={"version":"ops"}'

@test "cross-namespace: a granted route to the Service in gw-ops passes" {
  PROBE_OUT="$OPS_OK" run "$CHECKS/cross-namespace-route-needs-grant.sh"
  [ "$status" -eq 0 ]
  [[ "$output" == *"/ops is served by ops-report in gw-ops"* ]] || false
}

@test "cross-namespace: no route to ops-report, as activated, fails" {
  REFS=$'shop-v1 ' run "$CHECKS/cross-namespace-route-needs-grant.sh"
  [ "$status" -eq 1 ]
  [[ "$output" == *"no HTTPRoute in gw-shop sends traffic to ops-report in namespace gw-ops"* ]] || false
  refute_called kubectl " run "
}

@test "cross-namespace: the Service moved next to the route fails without a request" {
  REFS=$'shop-v1 \nops-report ' PROBE_OUT="$OPS_OK" run "$CHECKS/cross-namespace-route-needs-grant.sh"
  [ "$status" -eq 1 ]
  [[ "$output" == *"Moving the Service"* ]] || false
  refute_called kubectl " run "
}

@test "cross-namespace: a route to a gw-ops Service that was deleted fails" {
  OPS_SVC=no PROBE_OUT="$OPS_OK" run "$CHECKS/cross-namespace-route-needs-grant.sh"
  [ "$status" -eq 1 ]
  [[ "$output" == *"is not in namespace gw-ops"* ]] || false
}

@test "cross-namespace: a route without the ReferenceGrant is refused and says what to apply" {
  RESOLVED=$'False RefNotPermitted\nTrue ResolvedRefs' PROBE_OUT=$'code=500\nbody=' run "$CHECKS/cross-namespace-route-needs-grant.sh"
  [ "$status" -eq 1 ]
  [[ "$output" == *"RefNotPermitted"* ]] || false
  [[ "$output" == *"manifests/reference-grant.yaml"* ]] || false
  refute_called kubectl " run "
}

@test "cross-namespace: a route the Gateway has not reported on yet fails" {
  RESOLVED="" run "$CHECKS/cross-namespace-route-needs-grant.sh"
  [ "$status" -eq 1 ]
  [[ "$output" == *"no Gateway has reported"* ]] || false
}

@test "cross-namespace: a resolved route that answers 500 fails" {
  PROBE_OUT=$'code=500\nbody=' run "$CHECKS/cross-namespace-route-needs-grant.sh"
  [ "$status" -eq 1 ]
}

@test "cross-namespace: a route served by some other pod fails" {
  PROBE_OUT=$'code=200\nbody={"version":"v1"}' run "$CHECKS/cross-namespace-route-needs-grant.sh"
  [ "$status" -eq 1 ]
  [[ "$output" == *"not from the pod in gw-ops"* ]] || false
}

@test "cross-namespace: a cluster that cannot answer fails" {
  REFS=FAIL run "$CHECKS/cross-namespace-route-needs-grant.sh"
  [ "$status" -eq 1 ]
  RESOLVED=FAIL run "$CHECKS/cross-namespace-route-needs-grant.sh"
  [ "$status" -eq 1 ]
  PROBE_RC=1 PROBE_OUT="" run "$CHECKS/cross-namespace-route-needs-grant.sh"
  [ "$status" -eq 1 ]
}

# ── legacy-ingress-removed ───────────────────────────────────────────────────

@test "ingress: an empty namespace passes" {
  INGRESSES="" run "$CHECKS/legacy-ingress-removed.sh"
  [ "$status" -eq 0 ]
}

@test "ingress: the Ingress still there, as activated, fails and names it" {
  INGRESSES="ingress.networking.k8s.io/shop" run "$CHECKS/legacy-ingress-removed.sh"
  [ "$status" -eq 1 ]
  [[ "$output" == *"ingress.networking.k8s.io/shop"* ]] || false
  [[ "$output" == *"kubectl -n gw-shop delete ingress shop"* ]] || false
}

@test "ingress: a cluster that cannot answer is not an empty namespace" {
  INGRESSES=FAIL run "$CHECKS/legacy-ingress-removed.sh"
  [ "$status" -eq 1 ]
  [[ "$output" == *"could not be read"* ]] || false
}
