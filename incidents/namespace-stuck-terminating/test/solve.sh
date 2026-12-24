#!/bin/sh
# The hand fix from solution.md, for the cluster suite: remove the mock the
# finalizer stands for, then take the finalizer off, and wait for the namespace.
set -eu
instance=$(kubectl -n preview-142 get mockservice inventory -o 'jsonpath={.status.instance}')
kubectl -n "${instance%%/*}" delete "deploy/${instance#*/}" "svc/${instance#*/}"
kubectl -n preview-142 patch mockservice inventory --type=merge -p '{"metadata":{"finalizers":null}}'
kubectl wait --for=delete namespace/preview-142 --timeout=120s
