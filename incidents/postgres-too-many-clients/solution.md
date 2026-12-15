# Solution: postgres-too-many-clients

## What happened

go-api moved onto the lab's Postgres last week. Each pod opens a pool of
connections at startup and keeps them open, so what the server sees is the pool
size times the number of pods. At a pool of 5 and two pods that is 10
connections, far under `max_connections` (100 by default), and the service was
healthy.

This morning's change raised `DB_POOL_SIZE` for the sale to a value that, over
all the pods, is more than the server will give clients. The pods that started
first opened their whole pool and hold every connection the server has. The
pod that started after them asks for its connections and gets
`FATAL: remaining connection slots are reserved for roles with the SUPERUSER
attribute (SQLSTATE 53300)` each time. The server keeps
`superuser_reserved_connections` (3 by default) for superusers; when those are
gone too, the same refusal reads `sorry, too many clients already`. It has
no connection, so every request to `/` that lands on it fails with a 500.

Nothing else breaks. `/health` and `/ready` never query the database, so every
pod stays Ready and stays in the Service, and nothing restarts. The error rate
is the share of requests that land on the pod with no connection, which is why
only some requests fail. The pool keeps retrying every few seconds, but no
connection is ever released, so it never gets one. The page is
`LabFaultErrorRate`.

## Diagnosis path

```bash
curl -s http://go-api.{{.IngressURLSuffix}}/
# {"error":"database: failed to connect to `user=app database=app`: server error
#   FATAL: remaining connection slots are reserved for roles with the SUPERUSER attribute (SQLSTATE 53300)"}  (some requests)
kubectl -n go-api get pods                    # all Ready, restarts 0
kubectl -n go-api logs <pod>                  # each pod: failing ones log the FATAL line

PRIMARY=$(kubectl -n postgres get cluster lab-postgres -o jsonpath='{.status.currentPrimary}')
kubectl -n postgres exec $PRIMARY -c postgres -- psql -U postgres -c 'show max_connections'
kubectl -n postgres exec $PRIMARY -c postgres -- psql -U postgres -c \
  "select usename, client_addr, count(*) from pg_stat_activity group by 1, 2 order by 3 desc"
kubectl -n go-api get deploy go-api -o jsonpath='{.spec.template.spec.containers[0].env}'
```

`pg_stat_activity` shows the app's user holding almost every connection, from
the address of one pod, and the pool size on the Deployment multiplied by the
replica count is above `max_connections`. In Grafana, *Application Request
Metrics* shows the 5xx share climb while *Pod Resources* shows nothing wrong,
and the app's `db_client_connection_count` series shows one pod holding
connections and another holding none.

## Fix

Make the pool size times the replicas fit under `max_connections`, with room
to spare for a rollout (during one, old and new pods hold connections at the
same time) and for the other clients of the database:

```bash
kubectl -n go-api set env deploy/go-api DB_POOL_SIZE=10
kubectl -n go-api rollout status deploy/go-api
```

Verify from the database and from the app:

```bash
kubectl -n postgres exec $PRIMARY -c postgres -- psql -U postgres -c \
  "select usename, count(*) from pg_stat_activity group by 1 order by 2 desc"
curl -s http://go-api.{{.IngressURLSuffix}}/        # "database":"ok", every time
```

Raising the limit also works, when the server has the memory for it: set
`max_connections` on the cluster (`kubectl -n postgres patch cluster lab-postgres
--type=merge -p '{"spec":{"postgresql":{"parameters":{"max_connections":"300"}}}}'`)
and CloudNativePG restarts the instances to apply it. Every connection costs
the server memory, so this is the weaker fix: the product still has to fit
under the new limit, and the pool is still larger than the app needs.

Verify with `labctl incident status`. The check asks every pod for `/` several
times and needs `"database":"ok"` from each, requires the app to still use the
database and to still run at least its original replicas (and two), and reads
the server's connection count to see that it has room left.

## The tempting wrong fixes

- **Scaling to one pod.** The single pod can hold every connection and the
  errors stop, but the service has lost its redundancy: the check fails it.
- **Removing `DATABASE_URL`.** The errors stop because the app no longer
  queries anything: the check fails it.
- **Deleting the failing pod.** The replacement starts with the same pool size
  and finds the same full server, so it fails the same way. Deleting the pod
  that holds the connections only passes the problem to the next one.

## Do this on your own cluster

The fault is a pool larger than the server's share for the pods that start
after the first one. To reproduce it, give go-api a `DATABASE_URL` for the lab's
Postgres (a Secret with that key, wired in with `kubectl set env
--from=secret/<name> --keys=DATABASE_URL`) and a pool so big that a single pod
takes every connection:

```bash
kubectl -n go-api scale deploy/go-api --replicas=0
kubectl -n go-api set env deploy/go-api DB_POOL_SIZE=130
kubectl -n go-api scale deploy/go-api --replicas=1   # let it open its pool
kubectl -n go-api scale deploy/go-api --replicas=2   # the second pod gets none
```

## Real-world parallel

Every replica multiplies the pool, so a pool that was sensible for one pod
becomes a problem when the autoscaler adds pods, and a rollout briefly doubles
it. The usual shape is a quiet service that falls over the first time it
scales, with Postgres healthy and the pods Ready. The long-term answer is a
connection pooler between the app and the database, such as PgBouncer
(CloudNativePG runs one for you as a `Pooler` resource): the app's pools
connect to the pooler, which multiplexes them onto a small, fixed number of
server connections, so the server's count no longer depends on how many pods
there are. Until then, budget it: `max_connections` minus the slots kept back
for superusers and for other clients, divided by the most pods you will ever
run, including the surge pods of a rollout.
