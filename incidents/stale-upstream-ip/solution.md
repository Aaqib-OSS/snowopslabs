# Solution: stale-upstream-ip

## What happened

`{{.WorkloadName}}` calls an upstream, `inventory`, by name on every request to `/`. The name is
served by a headless Service (`clusterIP: None`), so it resolves to the IP of the
upstream's pod and not to a virtual IP. The app resolves that name once, when it
starts, and dials the address it got for as long as it runs. That is what a JVM
does with a cached lookup, or a client that keeps the address it first resolved.

This morning the upstream's team redeployed. Its pod was replaced and the new one
took another IP. The name resolves correctly to the new pod, the upstream is
healthy and any other pod can call it, but the app keeps dialling the old
address, where nothing listens. Each request waits for a refused connection or a
timeout and the app answers 502. The app stays Ready, since its probes never
call the upstream, and it does not restart. The page is `LabFaultErrorRate`.

## Diagnosis path

```bash
curl -s http://{{.WorkloadName}}.{{.IngressURLSuffix}}/
# 502: the app's call to inventory fails (connection refused or a timeout; a 503 behind a mesh sidecar)
kubectl -n {{.WorkloadNamespace}} logs deploy/{{.WorkloadName}} | grep upstream   # first line: "upstream resolved once" and the address it kept
kubectl -n {{.WorkloadNamespace}} get pods -o wide                 # inventory has another IP than the one kept
kubectl -n {{.WorkloadNamespace}} get svc inventory                # CLUSTER-IP None: headless
kubectl -n {{.WorkloadNamespace}} run probe --rm -it --restart=Never --image=busybox -- nslookup inventory
kubectl -n {{.WorkloadNamespace}} run probe --rm -it --restart=Never --image=busybox -- wget -qO- -T 3 http://inventory:8080/
kubectl -n {{.WorkloadNamespace}} get deploy {{.WorkloadName}} -o jsonpath='{.spec.template.spec.containers[0].env}'
```

The name resolves to the IP the upstream's pod has now, and a call from another
pod succeeds, while the app's log names a different IP. The app's Deployment sets
`UPSTREAM_RESOLVE=once`, which makes it resolve the upstream's host once at
start. In Grafana, *Application Request Metrics* shows the 5xx share climb on
`{{.WorkloadName}}` while its pods look normal.

## Fix

Make the app look the name up again on every request:

```bash
kubectl -n {{.WorkloadNamespace}} set env deploy/{{.WorkloadName}} UPSTREAM_RESOLVE=per-request
kubectl -n {{.WorkloadNamespace}} rollout status deploy/{{.WorkloadName}}
```

Removing `UPSTREAM_RESOLVE` (`UPSTREAM_RESOLVE-`) does the same, as the default is
to resolve on every request. The other fix is on the upstream's side: give it a
Service with a stable IP and call that. A Service without `clusterIP: None`
selecting `app=inventory` keeps its address across redeploys, and kube-proxy
sends the connection to whichever pod is there. Create it, then point
`UPSTREAM_URL` at its name. A headless Service cannot be changed to a ClusterIP
one in place: delete it and create it again without `clusterIP: None`.

Verify with `labctl incident status`. The check reads the app's settings and
sends ten requests through its Service. It needs the app to keep calling the
upstream through a Service that routes to the upstream's pods, and it needs
either a lookup on every request or a Service that is not headless.

## The tempting wrong fixes

- **Restarting the app** (`kubectl rollout restart deploy/{{.WorkloadName}}`). The new pods resolve the
  name when they start, get the current IP, and the errors stop. The setting is
  unchanged, so the next redeploy of the upstream breaks them again. The check
  reads the settings, so it stays red.
- **Pointing the app at the pod's IP.** It works until the pod is replaced, and
  it is the same fault with the address written down. The check wants a Service
  name.
- **Removing `UPSTREAM_URL`.** The 502s stop because the app no longer calls
  anything. The check fails it: the dependency is part of what the app does.
- **Pointing it at another Service**, such as the echo-server's. The requests
  work and the app is not calling its upstream. The check needs the Service to
  select the upstream's pods.
- **Scaling the upstream or the app.** Neither changes which address the app
  dials.

## Do this on your own cluster

The fault is an app that resolves a name once and a name that stops pointing at
the same place. To reproduce it, run any service behind a headless Service, call
it from an app that caches the lookup (a JVM with `networkaddress.cache.ttl=-1`,
or a client that dials a stored IP), then replace the service's pod with
`kubectl rollout restart`.

## Real-world parallel

Any client that caches a lookup longer than the address lives hits this: the JVM
with a security manager caches forever, a connection pool built at start holds
sockets to pods that are gone, and a gRPC channel with pick-first keeps one
address. It shows up after the other team deploys, in an app that did not
change. The durable answers are a Service with a stable IP, a client that
re-resolves (a short DNS TTL, a resolver that watches endpoints), or a retry that
discards the connection and looks the name up again.
