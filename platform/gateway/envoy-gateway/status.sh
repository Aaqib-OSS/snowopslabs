#!/usr/bin/env bash
set -euo pipefail

NAMESPACE="envoy-gateway-system"

echo "=== Envoy Gateway Status ==="
echo ""

if ! kubectl get namespace "$NAMESPACE" >/dev/null 2>&1; then
  echo "Envoy Gateway is not installed (namespace $NAMESPACE not found)"
  exit 0
fi

echo "Pods:"
kubectl get pods -n "$NAMESPACE" -o wide 2>/dev/null || echo "  No pods found"
echo ""

echo "GatewayClass:"
kubectl get gatewayclass eg 2>/dev/null || echo "  GatewayClass 'eg' not found"
echo ""

echo "Gateways:"
kubectl get gateways.gateway.networking.k8s.io --all-namespaces 2>/dev/null || echo "  No gateways found"
echo ""

echo "HTTPRoutes:"
kubectl get httproutes.gateway.networking.k8s.io --all-namespaces 2>/dev/null || echo "  No HTTPRoutes found"
echo ""

echo "Controller version:"
kubectl get deployment envoy-gateway -n "$NAMESPACE" -o jsonpath='{.spec.template.spec.containers[0].image}' 2>/dev/null || echo "  Not available"
echo ""
