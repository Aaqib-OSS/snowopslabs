#!/bin/sh
# The hand fix from solution.md, for the cluster suite: give the pod an fsGroup,
# and wait for the release.
set -eu
kubectl -n "$WORKLOAD_NAMESPACE" patch deploy "$WORKLOAD_NAME" --type=strategic \
  -p '{"spec":{"template":{"spec":{"securityContext":{"fsGroup":10001}}}}}'
kubectl -n "$WORKLOAD_NAMESPACE" rollout status "deploy/$WORKLOAD_NAME" --timeout=180s
