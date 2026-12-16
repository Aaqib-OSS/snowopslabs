# Hints: postgres-too-many-clients

## Hint 1
Some requests fail and some do not, and every pod is Ready, so look at which
pods are failing. Ask the app: `curl -s http://go-api.{{.IngressURLSuffix}}/`
prints the error it returns when it fails. Then read the logs of each pod
separately: `kubectl logs -n go-api <pod>`. Do the pods that fail say the same
thing, and do the pods that work say anything?

## Hint 2
The failing pods log a `FATAL` line from Postgres itself, with
`SQLSTATE 53300`: `too many connections for role "app"`. The server is
refusing a connection because that database role is already using every one it
is allowed, while the server as a whole has room. Count the role's connections
from the database's primary, grouped by who holds them:
`kubectl -n postgres exec $(kubectl -n postgres get cluster lab-postgres -o jsonpath='{.status.currentPrimary}') -c postgres -- psql -U postgres -c "select usename, client_addr, count(*) from pg_stat_activity group by 1, 2 order by 3 desc"`.
Which client holds them, and how many does it hold? Then find what the role is
allowed: `select rolname, rolconnlimit from pg_roles where rolname = 'app';`.

## Hint 3
A Go service like this one opens its connections when it starts and keeps
them, so the database sees the pool size times the number of pods. Compare that
product with the role's `rolconnlimit`. The pool size is an environment
variable on the Deployment:
`kubectl -n go-api get deploy go-api -o yaml | grep -B1 -A1 POOL`. The limit is
the DBA's quota for this service, not a setting to change from the app's side:
the product has to fit under it.
