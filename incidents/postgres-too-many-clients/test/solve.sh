#!/bin/sh
# The hand fix from solution.md, for the cluster suite: size the pool so that
# every pod's share fits under the server's max_connections with room to
# spare, and wait for the rollout.
set -eu
replicas=$(kubectl -n "$WORKLOAD_NAMESPACE" get deploy "$WORKLOAD_NAME" -o 'jsonpath={.spec.replicas}')
primary=$(kubectl -n postgres get cluster lab-postgres -o 'jsonpath={.status.currentPrimary}')
max=$(kubectl -n postgres exec "$primary" -c postgres -- psql -U postgres -tAc 'show max_connections')
replicas=${replicas:-2}
max=${max:-100}
pool=$(((max - 20) / (replicas * 2)))
[ "$pool" -ge 1 ] || pool=1
kubectl -n "$WORKLOAD_NAMESPACE" set env "deploy/$WORKLOAD_NAME" "DB_POOL_SIZE=$pool"
kubectl -n "$WORKLOAD_NAMESPACE" rollout status "deploy/$WORKLOAD_NAME" --timeout=180s
