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
Call the upstream by the short name the app uses, once from a throwaway pod
in the go-api namespace and once from the app's own pod:
`kubectl -n go-api run dnstest --rm -it --restart=Never --image=busybox:1.36 -- wget -qO- -T 3 http://echo-server.echo-server:8080/`
and `kubectl -n go-api exec deploy/go-api -c go-api -- wget -qO- -T 3 http://echo-server.echo-server:8080/`.
Both pods are in the same namespace. Why does the name resolve in one and not the other?

## Hint 3
A short name only works through the search list in the pod's `/etc/resolv.conf`,
and the pod spec decides what that file holds. Compare the app's pods with the
throwaway pod: `kubectl -n go-api get deploy go-api -o
jsonpath='{.spec.template.spec.dnsPolicy}{"\n"}{.spec.template.spec.dnsConfig}{"\n"}'`
and the resolver file in the app's pod:
`kubectl -n go-api debug -it deploy/go-api --image=busybox:1.36 --target=go-api -- cat /etc/resolv.conf`.
What search domains does the app's pod have, and which of the names the lookup
tried could exist?
