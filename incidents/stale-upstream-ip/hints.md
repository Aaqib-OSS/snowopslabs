# Hints: stale-upstream-ip

## Hint 1
Find out where the request fails. `curl -s http://{{.WorkloadName}}.{{.IngressURLSuffix}}/` prints the error
the app returns: it is the app's call to its upstream that fails, not the request
to the app. Then call the upstream yourself, from a pod that is not the app, with
`kubectl -n {{.WorkloadNamespace}} run probe --rm -it --restart=Never --image=busybox -- wget -qO- -T 3 <upstream URL>`.
Does it answer? What does the app log when its call fails?

## Hint 2
Look at the app's log from the top, not only the failures:
`kubectl -n {{.WorkloadNamespace}} logs deploy/{{.WorkloadName}} | head`. When it starts, it logs the
upstream and the address it will use. Its failures end in `connection refused`
or a timeout (behind a service mesh sidecar, a 503 from the proxy). Compare that
address with the IP of the upstream's pod now
(`kubectl -n {{.WorkloadNamespace}} get pods -o wide`) and with what the name resolves to (`nslookup`
from the probe pod). When did the upstream's pod last change, and when did the
app last start?

## Hint 3
The app looked the name up once and kept the answer. That is safe when the name
gives a stable address and wrong when it gives a pod IP, which is what a headless
Service does (`kubectl -n {{.WorkloadNamespace}} get svc` shows `CLUSTER-IP None`). Read the app's
settings with `kubectl -n {{.WorkloadNamespace}} get deploy {{.WorkloadName}} -o yaml` and look at what governs how it
resolves its upstream. Either the app looks the name up again on each request, or
it calls a Service that has a stable IP.
