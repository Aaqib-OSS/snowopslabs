#!/usr/bin/env bats
# SPDX-License-Identifier: Apache-2.0
#
# gateway-api-migration's stage and unstage scripts: the Ingress is staged in the
# form the active ingress controller understands, a controller the scenario does
# not know stops activation, and teardown removes the Ingress and what the
# learner applied from the snippets.

load 'helpers/stub'

setup() {
  stub_setup
  ROOT="$(project_root)"
  STAGE="$ROOT/scenarios/gateway-api-migration/scripts/stage-legacy-edge.sh"
  UNSTAGE="$ROOT/scenarios/gateway-api-migration/scripts/unstage-legacy-edge.sh"
  export DOMAIN_SUFFIX=snowops.localhost APPLIED="$BATS_TEST_TMPDIR/applied"
  : >"$APPLIED"
  # NS_EXISTS=no makes the shop namespace missing; DELETE_INGRESS_FAILS=yes
  # makes deleting the Ingress fail, as an unreachable API would. A configmap
  # create prints the manifest the way --dry-run=client -o yaml does.
  stub_script kubectl <<'STUB'
case "$*" in
  "apply -f -") cat >>"$APPLIED" ;;
  "get namespace gw-shop") [ "${NS_EXISTS:-yes}" = yes ] || exit 1 ;;
  *"create configmap shop-edge"*) printf 'kind: ConfigMap\ndata:\n  %s\n' "${*#*--from-literal=}" ;;
  *"delete ingress shop"*) [ "${DELETE_INGRESS_FAILS:-no}" = no ] || exit 1 ;;
esac
exit 0
STUB
}

teardown() { stub_teardown; }

# in_order <name> <substring>... fails unless the calls appear in that order.
in_order() {
  local name="$1" last=0 n
  shift
  for want in "$@"; do
    n=$(calls_for "$name" | tail -n "+$((last + 1))" | grep -n -F -- "$want" | head -1 | cut -d: -f1)
    [ -n "$n" ] || { echo "no $name call with '$want' after the previous step"; return 1; }
    last=$((last + n))
  done
}

@test "stage: traefik gets a stripPrefix Middleware and an Ingress that names it" {
  INGRESS_CLASS=traefik run "$STAGE"
  [ "$status" -eq 0 ]
  grep -q "kind: Middleware" "$APPLIED"
  grep -q -- "- /shop" "$APPLIED"
  grep -q "traefik.ingress.kubernetes.io/router.middlewares: gw-shop-strip-shop@kubernetescrd" "$APPLIED"
  grep -q "ingressClassName: traefik" "$APPLIED"
  grep -q "host: shop.snowops.localhost" "$APPLIED"
  assert_called kubectl "--from-literal=ingress_addr=traefik.traefik.svc.cluster.local"
}

@test "stage: nginx gets the regex rewrite annotations and no Middleware" {
  INGRESS_CLASS=nginx run "$STAGE"
  [ "$status" -eq 0 ]
  ! grep -q "kind: Middleware" "$APPLIED"
  grep -q 'nginx.ingress.kubernetes.io/use-regex: "true"' "$APPLIED"
  grep -q 'nginx.ingress.kubernetes.io/rewrite-target: /$2' "$APPLIED"
  grep -qF 'path: /shop(/|$)(.*)' "$APPLIED"
  grep -q "ingressClassName: nginx" "$APPLIED"
  assert_called kubectl "--from-literal=ingress_addr=ingress-nginx-controller.ingress-nginx.svc.cluster.local"
}

@test "stage: the class defaults to traefik" {
  run "$STAGE"
  [ "$status" -eq 0 ]
  grep -q "ingressClassName: traefik" "$APPLIED"
}

@test "stage: another ingress class stops with what to set, and applies nothing" {
  INGRESS_CLASS=haproxy run "$STAGE"
  [ "$status" -eq 1 ]
  [[ "$output" == *"INGRESS_PROVIDER=traefik or INGRESS_PROVIDER=nginx"* ]] || false
  [ ! -s "$APPLIED" ]
}

@test "stage: a missing shop namespace stops with the command that re-applies it" {
  NS_EXISTS=no INGRESS_CLASS=traefik run "$STAGE"
  [ "$status" -eq 1 ]
  [[ "$output" == *"labctl scenario up gateway-api-migration --force"* ]] || false
  [ ! -s "$APPLIED" ]
}

@test "unstage: removes the learner's Gateway objects, the Ingress and the edge config" {
  run "$UNSTAGE"
  [ "$status" -eq 0 ]
  in_order kubectl "delete httproute,gateway --all" "delete ingress shop" "delete configmap shop-edge"
  assert_called kubectl "-n gw-ops delete referencegrant --all"
  assert_called kubectl "delete certificate shop-tls"
}

@test "unstage: a second run on a lab already cleaned succeeds" {
  run "$UNSTAGE"
  run "$UNSTAGE"
  [ "$status" -eq 0 ]
}

@test "unstage: fails when the Ingress cannot be deleted, so the scenario stays active" {
  DELETE_INGRESS_FAILS=yes run "$UNSTAGE"
  [ "$status" -ne 0 ]
  refute_called kubectl "delete configmap shop-edge"
}
