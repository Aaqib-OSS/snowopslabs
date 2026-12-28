#!/bin/sh
# The hand fix from solution.md, for the cluster suite: give the container its
# CPU request and limit back, and wait for the rollout. The autoscaler does the
# rest.
set -eu
kubectl -n "$WORKLOAD_NAMESPACE" set resources "deploy/$WORKLOAD_NAME" \
  --requests=cpu=50m --limits=cpu=200m
kubectl -n "$WORKLOAD_NAMESPACE" rollout status "deploy/$WORKLOAD_NAME" --timeout=180s
