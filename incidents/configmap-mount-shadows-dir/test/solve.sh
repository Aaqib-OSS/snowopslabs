#!/bin/sh
# The hand fix from solution.md, for the cluster suite: mount only the
# settings file, so the rest of the directory stays visible, and wait.
set -eu
kubectl -n "$WORKLOAD_NAMESPACE" patch deploy "$WORKLOAD_NAME" --type=json -p \
  '[{"op":"replace","path":"/spec/template/spec/containers/0/volumeMounts/0","value":{"name":"settings","mountPath":"/app/config.yaml","subPath":"config.yaml","readOnly":true}}]'
kubectl -n "$WORKLOAD_NAMESPACE" rollout status "deploy/$WORKLOAD_NAME" --timeout=180s
