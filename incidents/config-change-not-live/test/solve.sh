#!/bin/sh
# The hand fix from solution.md, for the cluster suite: replace the pods, so the
# new ones start with the settings as they are now.
set -eu
kubectl -n "$WORKLOAD_NAMESPACE" rollout restart "deploy/$WORKLOAD_NAME"
kubectl -n "$WORKLOAD_NAMESPACE" rollout status "deploy/$WORKLOAD_NAME" --timeout=180s
