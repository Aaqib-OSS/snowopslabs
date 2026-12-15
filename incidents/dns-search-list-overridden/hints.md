# Hints: dns-search-list-overridden

## Hint 1
The app is answering, so ask it what is wrong: `curl -s
http://go-api.{{.IngressURLSuffix}}/` prints the error it returns, and
`kubectl logs -n go-api deploy/go-api` shows the same line for every failed
request. Read the whole error: which step of the call to the dependency
failed, and which name did it try to look up?

## Hint 2
The call fails at the **lookup**: the name does not exist, so the app never
connects. The server it asked is the cluster DNS and it answered, so DNS is up.
Look up the same name from a throwaway pod in the go-api namespace, in the
short form the app uses and in the full form:
`kubectl -n go-api run dnstest --rm -it --restart=Never --image=busybox:1.36 --
sh -c 'nslookup echo-server.echo-server; nslookup echo-server.echo-server.svc.cluster.local'`.
Which one works from the throwaway pod, and which one does the app get?

## Hint 3
A short name only works through the search list in the pod's `/etc/resolv.conf`,
and the pod spec decides what that file holds. Compare the app's pods with the
throwaway pod: `kubectl -n go-api get deploy go-api -o
jsonpath='{.spec.template.spec.dnsPolicy}{"\n"}{.spec.template.spec.dnsConfig}{"\n"}'`
and the resolver file in the app's pod:
`kubectl -n go-api debug -it deploy/go-api --image=busybox:1.36 --target=go-api -- cat /etc/resolv.conf`.
What search domains does the app's pod have, and which of the names the lookup
tried could exist?
