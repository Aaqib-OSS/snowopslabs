#!/usr/bin/env bash
set -euo pipefail

# Envoy Gateway: a Gateway API implementation. Installs the controller, the
# Gateway API and Envoy Gateway CRDs the chart bundles, and the `eg` GatewayClass.
# Selected with `labctl platform up gateway`. Portable + idempotent.
#
# Config (env, with defaults - scripts never source .env themselves):
#   ENVOY_GATEWAY_CHART_VERSION   pinned gateway-helm chart version (config/versions.env)

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
NAMESPACE="envoy-gateway-system"
RELEASE="eg"
CHART="oci://docker.io/envoyproxy/gateway-helm"
CHART_VERSION="${ENVOY_GATEWAY_CHART_VERSION:-1.10.0}"
# shellcheck source=../../_lib/helm.sh
. "$(cd "$SCRIPT_DIR/../.." && pwd)/_lib/helm.sh"

echo "Installing Envoy Gateway ${CHART_VERSION} (namespace=${NAMESPACE})..."

# helm upgrade never updates CRDs, so an upgrade applies the pinned chart's CRDs
# first. A first install leaves them to Helm, whose own CRD install conflicts on
# .spec.versions with fields applied here.
# Helm prints its pull progress on stdout for an OCI chart, so the CRDs are read
# from an unpacked copy rather than from the registry ref.
if helm status "$RELEASE" -n "$NAMESPACE" >/dev/null 2>&1; then
  echo "Applying the Envoy Gateway ${CHART_VERSION} CRDs (helm upgrade does not update CRDs)..."
  CHART_DIR="$(mktemp -d "${TMPDIR:-/tmp}/envoy-gateway-chart.XXXXXX")"
  trap 'rm -rf "$CHART_DIR"' EXIT
  helm pull "$CHART" --version "$CHART_VERSION" --untar --untardir "$CHART_DIR" >/dev/null
  helm show crds "$CHART_DIR/gateway-helm" |
    kubectl apply --server-side --force-conflicts -f -
fi

helm_upgrade_install "$RELEASE" "$NAMESPACE" "$CHART" \
  --version "$CHART_VERSION" \
  --namespace "$NAMESPACE" \
  --create-namespace \
  -f "$SCRIPT_DIR/values.yaml" \
  --wait --timeout 5m

echo "Waiting for the Envoy Gateway controller to be ready..."
kubectl rollout status deployment/envoy-gateway -n "$NAMESPACE" --timeout=180s

echo "Applying the 'eg' GatewayClass..."
kubectl apply -f "$SCRIPT_DIR/gatewayclass.yaml"
kubectl wait gatewayclass/eg --for=condition=Accepted --timeout=120s

echo ""
echo "Envoy Gateway installed successfully."
echo "    Controller: namespace '$NAMESPACE'"
echo "    GatewayClass: eg (each Gateway gets a ClusterIP Service)"
echo "    Reach a Gateway from your machine with:"
echo "      kubectl port-forward -n $NAMESPACE svc/<envoy service> 8080:<listener port>"
echo "    Find the service: kubectl get svc -n $NAMESPACE -l gateway.envoyproxy.io/owning-gateway-name=<gateway>"
