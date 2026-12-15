#!/bin/sh
# The hand fix from solution.md, for the cluster suite: give the pods the
# cluster's own resolver and search list back, and wait for the rollout.
set -eu
kubectl -n "$WORKLOAD_NAMESPACE" patch "deploy/$WORKLOAD_NAME" --type=json -p \
  '[{"op":"add","path":"/spec/template/spec/dnsPolicy","value":"ClusterFirst"},{"op":"remove","path":"/spec/template/spec/dnsConfig"}]'
kubectl -n "$WORKLOAD_NAMESPACE" rollout status "deploy/$WORKLOAD_NAME" --timeout=180s
