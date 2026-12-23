#!/bin/sh
# Adds the Gateway API and InferencePool definitions, and keeps any the
# cluster has already. Those it adds carry a label, so teardown removes only
# them.
set -eu

# pin <name> prints a version from the environment or the lab's version file.
pin() {
  eval "value=\${$1:-}"
  echo "${value:-$(sed -n "s/^$1=//p" "$PROJECT_ROOT/config/versions.env")}"
}
GATEWAY_API_VERSION=$(pin GATEWAY_API_VERSION)
INFERENCE_EXTENSION_VERSION=$(pin INFERENCE_EXTENSION_VERSION)

add() {
  echo "Adding the $1 definitions..."
  kubectl apply --server-side -f "$2" >/dev/null
  kubectl label -f "$2" app.kubernetes.io/part-of=llm-inference-routing --overwrite >/dev/null
}

has() { kubectl get crd "$1" >/dev/null 2>&1; }

has httproutes.gateway.networking.k8s.io || add "Gateway API $GATEWAY_API_VERSION" \
  "https://github.com/kubernetes-sigs/gateway-api/releases/download/$GATEWAY_API_VERSION/standard-install.yaml"
has inferencepools.inference.networking.k8s.io || add "InferencePool $INFERENCE_EXTENSION_VERSION" \
  "https://github.com/kubernetes-sigs/gateway-api-inference-extension/releases/download/$INFERENCE_EXTENSION_VERSION/manifests.yaml"
kubectl wait --for=condition=Established crd/gateways.gateway.networking.k8s.io \
  crd/inferencepools.inference.networking.k8s.io --timeout=60s >/dev/null

# class_within <seconds> waits for Istio's GatewayClass.
class_within() {
  waited=0
  until kubectl get gatewayclass istio >/dev/null 2>&1; do
    [ "$waited" -lt "$1" ] || return 1
    sleep 2
    waited=$((waited + 2))
  done
}

# Istio adds its class when the definitions first appear. After they were
# removed for a while it no longer tries, until it sees a class of its own.
if ! class_within 20; then
  kubectl apply -f - >/dev/null <<'CLASS'
apiVersion: gateway.networking.k8s.io/v1
kind: GatewayClass
metadata:
  name: istio
spec:
  controllerName: istio.io/gateway-controller
CLASS
fi
kubectl wait --for=condition=Accepted gatewayclass/istio --timeout=60s >/dev/null || {
  echo "Istio did not accept its GatewayClass. Look: kubectl -n istio-system logs deploy/istiod --tail=20" >&2
  exit 1
}
echo "The cluster knows Gateways and InferencePools, and Istio serves them."
