#!/bin/sh
# Removes the definitions this drill added, unless someone else uses them now.
set -eu

others=$(kubectl get gateways.gateway.networking.k8s.io,httproutes.gateway.networking.k8s.io -A \
  -o jsonpath='{range .items[*]}{.metadata.namespace}{"\n"}{end}' 2>/dev/null | grep -cvx llm-lab || true)
if [ "${others:-0}" -gt 0 ]; then
  echo "Kept the Gateway API definitions: $others objects in other namespaces use them."
  exit 0
fi
# Istio adds its two classes wherever the definitions are. Any other class is
# a second controller, which stops working without them.
if kubectl get gatewayclass -o name 2>/dev/null | grep -qvE '/istio(-remote)?$'; then
  echo "Kept the Gateway API definitions: another gateway controller uses them."
  exit 0
fi
kubectl delete crd,validatingadmissionpolicy,validatingadmissionpolicybinding \
  -l app.kubernetes.io/part-of=llm-inference-routing --ignore-not-found
