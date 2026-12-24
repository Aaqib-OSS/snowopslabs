#!/bin/sh
# The hand fix from solution.md, for the cluster suite: give the toleration the
# effect the node's taint has, and wait for the release.
set -eu
kubectl -n "$WORKLOAD_NAMESPACE" patch deploy "$WORKLOAD_NAME" --type=json -p \
  '[{"op":"replace","path":"/spec/template/spec/tolerations/0/effect","value":"NoSchedule"}]'
kubectl -n "$WORKLOAD_NAMESPACE" rollout status "deploy/$WORKLOAD_NAME" --timeout=180s
