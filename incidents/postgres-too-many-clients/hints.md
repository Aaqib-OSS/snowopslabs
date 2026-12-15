# Hints: postgres-too-many-clients

## Hint 1
Some requests fail and some do not, and every pod is Ready, so look at which
pods are failing. Ask the app: `curl -s http://go-api.{{.IngressURLSuffix}}/`
prints the error it returns when it fails. Then read the logs of each pod
separately: `kubectl logs -n go-api <pod>`. Do the pods that fail say the same
thing, and do the pods that work say anything?

## Hint 2
The failing pods log a `FATAL` line from Postgres itself, with
`SQLSTATE 53300`: `remaining connection slots are reserved for roles with the
SUPERUSER attribute`. Once even those reserved slots are taken, the same code
reads `sorry, too many clients already`. Either way the server is refusing to
open another connection because it has reached the number of clients it
allows. That number is `max_connections`, and each open connection is one row
of `pg_stat_activity`. Count them from the database's primary, grouped by who
holds them:
`kubectl -n postgres exec $(kubectl -n postgres get cluster lab-postgres -o jsonpath='{.status.currentPrimary}') -c postgres -- psql -U postgres -c "select usename, client_addr, count(*) from pg_stat_activity group by 1, 2 order by 3 desc"`.
Which clients hold them, and how many does each hold?

## Hint 3
A Go service like this one opens its connections when it starts and keeps
them, so the server sees the pool size times the number of pods. Compare that
product with `max_connections` (`show max_connections;` in the same psql). The
pool size is an environment variable on the Deployment:
`kubectl -n go-api get deploy go-api -o yaml | grep -B1 -A1 POOL`. Either the
product has to fit under the limit, or the limit has to be raised.
