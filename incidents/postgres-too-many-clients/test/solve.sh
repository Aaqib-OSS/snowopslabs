#!/bin/sh
# The hand fix from solution.md, for the cluster suite: size the pool so that
# every pod's share fits under the app role's connection limit with room to
# spare, and wait for the rollout.
set -eu
replicas=$(kubectl -n "$WORKLOAD_NAMESPACE" get deploy "$WORKLOAD_NAME" -o 'jsonpath={.spec.replicas}')
primary=$(kubectl -n postgres get cluster lab-postgres -o 'jsonpath={.status.currentPrimary}')
role=$(kubectl -n postgres get secret lab-postgres-app -o 'go-template={{.data.username | base64decode}}')
limit=$(kubectl -n postgres exec "$primary" -c postgres -- psql -U postgres -tAc "select rolconnlimit from pg_roles where rolname = '$role'")
replicas=${replicas:-2}
limit=${limit:-40}
pool=$((limit / (replicas * 2)))
[ "$pool" -ge 1 ] || pool=1
kubectl -n "$WORKLOAD_NAMESPACE" set env "deploy/$WORKLOAD_NAME" "DB_POOL_SIZE=$pool"
kubectl -n "$WORKLOAD_NAMESPACE" rollout status "deploy/$WORKLOAD_NAME" --timeout=180s
