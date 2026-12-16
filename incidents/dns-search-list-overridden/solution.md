# Solution: dns-search-list-overridden

## What happened

This morning's rollout gave the go-api pods their own resolver settings. The
Deployment now has `dnsPolicy: None` and a `dnsConfig` with the cluster DNS
server, `options: ndots:1` and a search list of only `cluster.local`. The
change was written to trim DNS lookups. go-api calls its upstream by a short
name, `http://echo-server.echo-server:8080/` (Service, dot, namespace), which
only resolves because the pod's search list normally holds
`go-api.svc.cluster.local svc.cluster.local cluster.local`. With the list cut
to `cluster.local`, the lookup of `echo-server.echo-server` tries two names:

1. `echo-server.echo-server.` (the name as given, tried first because it has
   one dot and `ndots` is 1)
2. `echo-server.echo-server.cluster.local.`

Services live under `svc.cluster.local`, so neither exists. CoreDNS answers
NXDOMAIN for both and the app logs `lookup echo-server.echo-server on
10.43.0.10:53: no such host`. The full name,
`echo-server.echo-server.svc.cluster.local`, has four dots, is tried as given
and resolves.

Nothing else breaks. The change touches name lookups only, so inbound traffic
arrives as before, `/health` needs no lookup, and `/ready` reports the
upstream's error without failing, so every pod stays Ready and nothing
restarts.

## Why `ndots` alone is not the cause

`ndots` does not switch search-domain expansion off. For a name without a
trailing dot, both the Go resolver and glibc try every entry of the search
list; `ndots` only decides the order. A name with at least `ndots` dots is
tried as given first and then with each suffix; a name with fewer dots gets
the suffixes first and the bare name last. A failed (NXDOMAIN) attempt moves
on to the next candidate. So `ndots:0` or `ndots:1` on its own never stops
`echo-server.echo-server` from resolving: the search list still has
`svc.cluster.local` in it. What breaks the name is the dropped
`svc.cluster.local` entry. Raising `ndots` on top of the override does not
help either: with `ndots:5` the name is tried with `cluster.local` first and
as given last, and neither exists.

Under `dnsPolicy: ClusterFirst` a `searches` list in `dnsConfig` is merged with
the cluster's list, never replacing it. That is why this fault needs
`dnsPolicy: None`, where the pod gets exactly what its spec lists.

## Diagnosis path

```bash
curl -s http://go-api.{{.IngressURLSuffix}}/
# {"error":"upstream: Get \"http://echo-server.echo-server:8080/\":
#   dial tcp: lookup echo-server.echo-server on 10.43.0.10:53: no such host"}
curl -s http://go-api.{{.IngressURLSuffix}}/health            # {"status":"ok"}

# The short name works from a plain pod in the namespace, and not from the app's pod
kubectl -n go-api run dnstest --rm -it --restart=Never --image=busybox:1.36 -- \
  wget -qO- -T 3 http://echo-server.echo-server:8080/          # the echo response
kubectl -n go-api exec deploy/go-api -c go-api -- \
  wget -qO- -T 3 http://echo-server.echo-server:8080/          # bad address

# What the app's pods are told to use
kubectl -n go-api get deploy go-api \
  -o jsonpath='{.spec.template.spec.dnsPolicy}{"\n"}{.spec.template.spec.dnsConfig}{"\n"}'
# None
# {"nameservers":["10.43.0.10"],"options":[{"name":"ndots","value":"1"}],"searches":["cluster.local"]}

# The resolver file inside the pod (an ephemeral container shares it)
kubectl -n go-api debug -it deploy/go-api --image=busybox:1.36 --target=go-api -- cat /etc/resolv.conf
```

The short name fails and the full name works from a pod that has the app's
settings, which points at the search list and not at CoreDNS. In Grafana,
*Application Request Metrics* shows the 5xx rate climb on `/`, while *Pod
Resources* shows nothing wrong. The page is `LabFaultErrorRate`.

## Fix

Any of these makes the lookup work:

```bash
# 1. Back to the cluster's own resolver settings (the usual fix)
kubectl -n go-api patch deploy go-api --type=json -p \
  '[{"op":"add","path":"/spec/template/spec/dnsPolicy","value":"ClusterFirst"},{"op":"remove","path":"/spec/template/spec/dnsConfig"}]'

# 2. Keep the override and give it the entry the short name needs
kubectl -n go-api patch deploy go-api --type=json -p \
  '[{"op":"add","path":"/spec/template/spec/dnsConfig/searches","value":["svc.cluster.local","cluster.local"]}]'

# 3. Call the upstream by its full name
kubectl -n go-api set env deploy/go-api UPSTREAM_URL=http://echo-server.echo-server.svc.cluster.local:8080/
```

Each change rolls the pods. Verify with `labctl incident status`. The check
needs several requests to `/` through the go-api Service to succeed, each one
calling the upstream, and the app to still call echo-server by its name.

## The tempting wrong fixes

- **Restarting the pods.** They start with the same pod spec and the same
  resolver file, so the lookup fails again.
- **Restarting or scaling CoreDNS.** It answers correctly: the names the app
  asks for do not exist.
- **Changing only `ndots`.** It changes the order of the candidates, not the
  list, so the short name still has no name that exists.
- **Removing `UPSTREAM_URL`.** `/` answers 200 because nothing is called any
  more. The check requires the call to the upstream to happen, so it fails.
- **Pointing `UPSTREAM_URL` at the Service's IP.** It works until the Service
  is recreated, and the check requires the name.

## Do this on your own cluster

```bash
kubectl -n go-api set env deploy/go-api UPSTREAM_URL=http://echo-server.echo-server:8080/
kubectl -n go-api patch deploy go-api --type=json -p \
  '[{"op":"add","path":"/spec/template/spec/dnsPolicy","value":"None"},{"op":"add","path":"/spec/template/spec/dnsConfig","value":{"nameservers":["10.43.0.10"],"searches":["cluster.local"],"options":[{"name":"ndots","value":"1"}]}}]'
```

Use your cluster's DNS address (`kubectl -n kube-system get svc kube-dns`) in
place of `10.43.0.10`.

## Real-world parallel

Advice to cut DNS load by lowering `ndots` or shortening the search list is
common, and it is easy to apply as a pod-level override. The cost is that
every short name the code or its config relies on stops working, and only in
the pods that got the override. The lesson: a pod's `/etc/resolv.conf` is part
of its spec, a lookup error that names the name it tried is read against that
file, and `dnsPolicy: None` means the pod gets nothing it does not list.
