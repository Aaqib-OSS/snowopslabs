# Solution: liveness-checks-dependency

## What happened

The platform team opened a planned Postgres maintenance window. It is a
NetworkPolicy in the database's namespace, `db-maintenance-window`, that lets
every namespace except the app's reach the Postgres pods, so the app's
connections to `lab-postgres-rw` on port 5432 are no longer answered. DNS
still works.

Some time before, someone made the app's `/health` check the database, to catch
broken connections: `HEALTH_CHECK_DATABASE=true`. The liveness probe asks
`/health`. While the database is reachable that is invisible. Once it is not,
`/health` answers 503, the kubelet counts three failures in a row (10 seconds
apart, after an initial delay of 10) and restarts the container, which comes
up, fails the same way and is killed again. A pod spends most of its time
starting or in back-off, so the Service has no endpoints for long stretches and
the whole app is down, including `/version` and every other page that never
touches the database.

The database being away is not the failure. An app that retries its connection
would have lost only the pages that need it and recovered when the window ended.
The restarts turned a degraded app into an outage: a restart cannot bring the
database back, so a liveness probe has no business depending on it. The page is
`LabFaultPodRestarting`.

## Diagnosis path

```bash
kubectl -n {{.WorkloadNamespace}} get pods                       # RESTARTS climbing, STATUS Running or CrashLoopBackOff
kubectl -n {{.WorkloadNamespace}} describe pod <pod>             # Last State: Terminated, Reason: Error, Exit Code: 0 or 143
                                                  # Events: Liveness probe failed: HTTP probe failed with statuscode: 503
kubectl -n {{.WorkloadNamespace}} get deploy {{.WorkloadName}} -o yaml          # livenessProbe: /health; env HEALTH_CHECK_DATABASE=true

kubectl get --raw /api/v1/namespaces/{{.WorkloadNamespace}}/pods/<pod>:{{.WorkloadPort}}/proxy/health    # fails: the database is not answering
kubectl get --raw /api/v1/namespaces/{{.WorkloadNamespace}}/pods/<pod>:{{.WorkloadPort}}/proxy/version   # answers: the app itself is fine
kubectl -n {{.WorkloadNamespace}} logs <pod>                     # the app starts and serves, then gets a termination signal

kubectl get networkpolicy -A                                    # postgres/db-maintenance-window: the announced window
kubectl -n postgres describe networkpolicy db-maintenance-window
```

The probe's own path is the evidence: it fails from outside the kubelet for the
same reason it fails inside it, and `/version` next to it works. In Grafana,
*Pod Resources* shows the restart counter rising with memory and CPU flat, and
*Application Request Metrics* shows the 5xx bursts as pods leave and rejoin
the Service.

## Fix

Make the liveness probe independent of the database. The app already has
a path that does not use it, `/ready`:

```bash
kubectl -n {{.WorkloadNamespace}} patch deploy {{.WorkloadName}} --type=json \
  -p '[{"op":"replace","path":"/spec/template/spec/containers/0/livenessProbe/httpGet/path","value":"/ready"}]'
kubectl -n {{.WorkloadNamespace}} rollout status deploy/{{.WorkloadName}}
```

Switching the database check off in `/health` (`kubectl -n {{.WorkloadNamespace}} set env
deploy/{{.WorkloadName}} HEALTH_CHECK_DATABASE-`) fixes it as well: `/health` is shallow again
and the probe can stay on it. Either way the app serves the pages that do not
need the database through the window, and returns to normal when it ends.

Verify with `labctl incident status`. The check needs the window still in
place, the app still configured for the database, a liveness probe whose own
path answers on a pod, no container killed in the last two minutes, every
replica ready and `/version` answering through the Service.

## The tempting wrong fixes

- **Deleting the NetworkPolicy.** The database is reachable, the probe passes
  and the restarts stop, but the window was announced and the app has to
  survive it: the check fails it.
- **Deleting the liveness probe.** Nothing restarts, and nothing restarts a
  genuinely hung process either. The check fails a container with no probe.
- **Restarting the deployment.** The new pods start, answer for a few seconds,
  and fail `/health` again: the check asks the probe's path on a pod and fails.
- **Raising `failureThreshold` or `initialDelaySeconds`.** The restarts come
  later, not never, and the probe's path still fails: the check fails it.
- **Removing `DATABASE_URL`.** The app stops using the database at all, so the
  window no longer tests anything: the check fails it.
- **Making readiness check the database.** Every pod leaves the Service for
  the whole window, so even `/version` stops answering: the check fails it.

## Do this on your own cluster

To see it in a lab, move an app onto a Postgres, turn the database check on and
close the database off from the app's namespace:

```bash
kubectl -n myapp set env deploy/myapp HEALTH_CHECK_DATABASE=true
kubectl -n myapp patch deploy myapp --type=json -p \
  '[{"op":"replace","path":"/spec/template/spec/containers/0/livenessProbe/httpGet/path","value":"/health"}]'
```

then apply a NetworkPolicy on the database's pods that admits every namespace
except the app's.

## Real-world parallel

A liveness probe answers one question: is this process stuck in a way only a
restart will clear? A dependency check answers a different one, and when the
dependency is shared the answer is the same for every pod at once. A database
failover, a rotated credential or a brief network blip then restarts the whole
fleet together, the restarts add connection storms and cold caches, and the
outage outlasts the thing that caused it. Keep liveness shallow and local. Use
readiness for "can I serve a request that needs this dependency right now", and
let the app degrade, retry and report the dependency in its own metrics.
Readiness has the same trap one step on: if every pod fails it at once, the
Service has no endpoints and the pages that never needed the dependency go down
with it.
