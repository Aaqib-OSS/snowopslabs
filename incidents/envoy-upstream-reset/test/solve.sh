#!/bin/sh
# The hand fix from solution.md, for the cluster suite: drop the protocol the
# Service's port declares.
set -eu
kubectl -n "$WORKLOAD_NAMESPACE" patch svc "$WORKLOAD_NAME-canary" --type=json \
  -p '[{"op":"remove","path":"/spec/ports/0/appProtocol"}]'
