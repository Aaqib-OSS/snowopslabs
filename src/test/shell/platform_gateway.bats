#!/usr/bin/env bats
# SPDX-License-Identifier: Apache-2.0
#
# platform/gateway/envoy-gateway: the CRD upgrade path, the GatewayClass, and an
# uninstall that removes the Gateway API CRDs only when no other implementation
# still uses them.

load 'helpers/stub'

setup() {
  stub_setup
  stub_command kubectl helm
  ROOT="$(project_root)"
  DIR="$ROOT/platform/gateway/envoy-gateway"
}

teardown() {
  stub_teardown
}

# line_of <name> <arg-substring> prints the call-log line number of the first
# matching call, so a test can assert the order of two calls.
line_of() {
  grep -n "^$1$(printf '\t').*$2" "$STUB_LOG" | head -1 | cut -d: -f1
}

# kubectl_cluster stubs kubectl as a cluster holding one Gateway of class eg,
# the GatewayClasses in the exported $CLASSES and a mix of Gateway API and other CRDs.
kubectl_cluster() {
  stub_script kubectl <<'STUB'
case "$*" in
  *"get gateways.gateway.networking.k8s.io"*) printf 'shop web\n' ;;
  *"get gatewayclasses.gateway.networking.k8s.io"*) printf '%b' "$CLASSES" ;;
  *"get crd -o name"*)
    printf '%s\n' \
      customresourcedefinition.apiextensions.k8s.io/envoyproxies.gateway.envoyproxy.io \
      customresourcedefinition.apiextensions.k8s.io/httproutes.gateway.networking.k8s.io \
      customresourcedefinition.apiextensions.k8s.io/xlistenersets.gateway.networking.x-k8s.io \
      customresourcedefinition.apiextensions.k8s.io/certificates.cert-manager.io ;;
esac
exit 0
STUB
}

@test "a first install leaves the CRDs to helm and installs the pinned chart" {
  stub_when helm "status eg" 1
  ENVOY_GATEWAY_CHART_VERSION=9.9.9 run bash "$DIR/install.sh"
  [ "$status" -eq 0 ]
  refute_called helm "show crds"
  refute_called kubectl "apply --server-side"
  assert_called helm "upgrade --install eg oci://docker.io/envoyproxy/gateway-helm --version 9.9.9"
}

# helm prints "Pulled:" and "Digest:" on stdout for an OCI ref, which kubectl
# then rejects as a document without apiVersion; the CRDs come from the
# unpacked chart instead.
@test "an upgrade applies the pinned chart's CRDs server-side before upgrading" {
  stub_when helm "status eg" 0 "STATUS: deployed"
  run bash "$DIR/install.sh"
  [ "$status" -eq 0 ]
  assert_called helm "pull oci://docker.io/envoyproxy/gateway-helm --version 1.10.0 --untar"
  assert_called helm "show crds"
  refute_called helm "show crds oci://"
  assert_called kubectl "apply --server-side --force-conflicts -f -"
  [ "$(line_of kubectl 'apply --server-side')" -lt "$(line_of helm 'upgrade --install')" ]
}

@test "a CRD apply that fails stops the upgrade" {
  stub_when helm "status eg" 0 "STATUS: deployed"
  stub_when kubectl "apply --server-side" 1
  run bash "$DIR/install.sh"
  [ "$status" -ne 0 ]
  refute_called helm "upgrade --install"
}

@test "install applies the eg GatewayClass and waits for it to be accepted" {
  run bash "$DIR/install.sh"
  [ "$status" -eq 0 ]
  assert_called kubectl "apply -f $DIR/gatewayclass.yaml"
  assert_called kubectl "wait gatewayclass/eg --for=condition=Accepted"
}

@test "a failed helm install fails the script and applies no GatewayClass" {
  stub_when helm "upgrade --install" 1
  run bash "$DIR/install.sh"
  [ "$status" -ne 0 ]
  refute_called kubectl "gatewayclass.yaml"
}

@test "a second install makes no destructive call" {
  stub_when helm "status eg" 0 "STATUS: deployed"
  run bash "$DIR/install.sh"
  [ "$status" -eq 0 ]
  reset_calls
  run bash "$DIR/install.sh"
  [ "$status" -eq 0 ]
  refute_called helm "uninstall"
  refute_called kubectl "delete"
}

@test "Gateways of class eg get a ClusterIP Service, not a LoadBalancer" {
  grep -q "type: ClusterIP" "$DIR/gatewayclass.yaml"
  ! grep -q "LoadBalancer" "$DIR/gatewayclass.yaml"
  grep -q "name: lab-proxy" "$DIR/gatewayclass.yaml"
  grep -q "kind: EnvoyProxy" "$DIR/gatewayclass.yaml"
}

@test "uninstall deletes the eg Gateways before removing the controller" {
  export CLASSES='eg\n'
  kubectl_cluster
  stub_when helm "status eg" 0 "STATUS: deployed"
  run bash "$DIR/uninstall.sh"
  [ "$status" -eq 0 ]
  assert_called kubectl '@.spec.gatewayClassName=="eg"'
  assert_called kubectl "delete gateways.gateway.networking.k8s.io web -n shop"
  [ "$(line_of kubectl 'delete gateways')" -lt "$(line_of helm 'uninstall eg')" ]
}

@test "uninstall removes the Gateway API CRDs when no other GatewayClass is left" {
  export CLASSES='eg\n'
  kubectl_cluster
  run bash "$DIR/uninstall.sh"
  [ "$status" -eq 0 ]
  assert_called kubectl "delete customresourcedefinition.apiextensions.k8s.io/envoyproxies.gateway.envoyproxy.io"
  assert_called kubectl "delete customresourcedefinition.apiextensions.k8s.io/httproutes.gateway.networking.k8s.io"
  assert_called kubectl "delete customresourcedefinition.apiextensions.k8s.io/xlistenersets.gateway.networking.x-k8s.io"
  refute_called kubectl "cert-manager.io"
}

@test "uninstall keeps the Gateway API CRDs while another GatewayClass uses them" {
  export CLASSES='eg\nistio\n'
  kubectl_cluster
  run bash "$DIR/uninstall.sh"
  [ "$status" -eq 0 ]
  assert_called kubectl "delete customresourcedefinition.apiextensions.k8s.io/envoyproxies.gateway.envoyproxy.io"
  refute_called kubectl "delete customresourcedefinition.apiextensions.k8s.io/httproutes"
  refute_called kubectl "delete customresourcedefinition.apiextensions.k8s.io/xlistenersets"
  [[ "$output" == *"GatewayClass istio still uses them"* ]] || false
}

@test "uninstall on a cluster without the Gateway API CRDs exits cleanly" {
  stub_when kubectl "get gateways" 1
  stub_when kubectl "get gatewayclasses" 1
  stub_when helm "status eg" 1
  run bash "$DIR/uninstall.sh"
  [ "$status" -eq 0 ]
  refute_called helm "uninstall"
}
