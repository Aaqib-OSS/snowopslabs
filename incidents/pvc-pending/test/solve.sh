#!/bin/sh
# The hand fix from solution.md, for the cluster suite: make the claim again
# without the class the cluster does not have, and wait for the release.
set -eu
claim="$WORKLOAD_NAME-uploads"
kubectl -n "$WORKLOAD_NAMESPACE" delete pvc "$claim"
kubectl -n "$WORKLOAD_NAMESPACE" apply -f - <<EOF
apiVersion: v1
kind: PersistentVolumeClaim
metadata:
  name: $claim
spec:
  accessModes: [ReadWriteOnce]
  resources:
    requests:
      storage: 1Gi
EOF
kubectl -n "$WORKLOAD_NAMESPACE" rollout status "deploy/$WORKLOAD_NAME" --timeout=180s
