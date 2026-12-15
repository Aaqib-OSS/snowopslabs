#!/bin/sh
# The hand fix from solution.md, for the cluster suite: have the app resolve
# the upstream's name on every request, and wait for the rollout.
set -eu
kubectl -n "$WORKLOAD_NAMESPACE" set env "deploy/$WORKLOAD_NAME" UPSTREAM_RESOLVE=per-request
kubectl -n "$WORKLOAD_NAMESPACE" rollout status "deploy/$WORKLOAD_NAME" --timeout=180s
