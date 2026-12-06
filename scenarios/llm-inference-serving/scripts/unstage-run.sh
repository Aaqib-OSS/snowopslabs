#!/bin/sh
# Removes the llm-serving namespace, and with it everything the learner applied
# there: the model server, its Service, the ScaledObject and the HPA KEDA made.
set -eu

kubectl delete namespace llm-serving --ignore-not-found --timeout=180s
echo "Removed namespace llm-serving."
