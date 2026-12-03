#!/usr/bin/env bash
set -euo pipefail

# Remove Envoy Gateway, the Gateways of its class and its CRDs. Idempotent.

NAMESPACE="envoy-gateway-system"
RELEASE="eg"
CLASS="eg"

echo "Uninstalling Envoy Gateway..."

# Gateways go first, while the controller still runs, so it removes the Envoy
# proxies it made for them and releases the GatewayClass finalizer.
{ kubectl get gateways.gateway.networking.k8s.io --all-namespaces \
  -o jsonpath="{range .items[?(@.spec.gatewayClassName==\"$CLASS\")]}{.metadata.namespace}{\" \"}{.metadata.name}{\"\n\"}{end}" \
  2>/dev/null || true; } |
  while read -r ns name; do
    [ -n "$name" ] || continue
    kubectl delete gateways.gateway.networking.k8s.io "$name" -n "$ns" --ignore-not-found --timeout=60s || true
  done
kubectl delete gatewayclasses.gateway.networking.k8s.io "$CLASS" --ignore-not-found --timeout=60s 2>/dev/null || true
kubectl delete envoyproxies.gateway.envoyproxy.io lab-proxy -n "$NAMESPACE" --ignore-not-found --timeout=60s 2>/dev/null || true

if helm status "$RELEASE" -n "$NAMESPACE" >/dev/null 2>&1; then
  helm uninstall "$RELEASE" -n "$NAMESPACE"
fi

# delete_crds <ERE> deletes every CRD whose name matches.
delete_crds() {
  { kubectl get crd -o name 2>/dev/null || true; } | { grep -E "$1" || true; } |
    while read -r crd; do
      kubectl delete "$crd" --ignore-not-found --timeout=120s || true
    done
}

# Helm leaves CRDs behind. The Gateway API CRDs are shared by every Gateway API
# implementation, so they go only when no other GatewayClass is left.
others="$({ kubectl get gatewayclasses.gateway.networking.k8s.io \
  -o jsonpath='{range .items[*]}{.metadata.name}{"\n"}{end}' 2>/dev/null || true; } |
  { grep -vx "$CLASS" || true; } | tr '\n' ' ')"
delete_crds '\.gateway\.envoyproxy\.io$'
if [ -z "${others% }" ]; then
  delete_crds '\.gateway\.networking\.(x-)?k8s\.io$'
else
  echo "Keeping the Gateway API CRDs: GatewayClass ${others% } still uses them."
fi

if kubectl get namespace "$NAMESPACE" >/dev/null 2>&1; then
  kubectl delete namespace "$NAMESPACE" --timeout=60s || true
fi

echo ""
echo "Envoy Gateway uninstalled."
