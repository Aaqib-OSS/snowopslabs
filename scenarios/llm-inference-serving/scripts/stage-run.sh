#!/bin/sh
# Starts a clean run: the llm-serving namespace with nothing left from an
# earlier run, and the run marker (ConfigMap llm-run) that records when this
# activation began. The checks measure their Prometheus windows from it.
set -eu

NS=llm-serving

kubectl create namespace "$NS" --dry-run=client -o yaml | kubectl apply -f -
# The model server, its Service and the autoscaler are the learner's to apply.
kubectl -n "$NS" delete scaledobject --all --ignore-not-found
kubectl -n "$NS" delete hpa --all --ignore-not-found
kubectl -n "$NS" delete deployment,service --all --ignore-not-found
kubectl -n "$NS" create configmap llm-run --from-literal=activated-at="$(date -u +%s)" \
  --dry-run=client -o yaml | kubectl apply -f -
echo "Namespace $NS is ready for the model server; the run starts now."
