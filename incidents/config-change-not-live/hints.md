# Hints: config-change-not-live

## Hint 1
Start with what the app says, not with what was changed. Ask it for a price and
read the error in the 502, or read
`kubectl logs deploy/{{.WorkloadName}} -n {{.WorkloadNamespace}} --tail=20`. It
names the address it tried to reach. Is that an address the pricing team still
runs? `kubectl get svc -n {{.WorkloadNamespace}}` lists what there is.

## Hint 2
The app calls the old address. Now look at what it was told to call. The
Deployment takes the setting from a ConfigMap:
`kubectl set env deploy/{{.WorkloadName}} -n {{.WorkloadNamespace}} --list`
names it, and `kubectl get configmap` shows its content. Compare that with what
a running pod really has:
`kubectl exec deploy/{{.WorkloadName}} -n {{.WorkloadNamespace}} -- printenv UPSTREAM_URL`.

## Hint 3
The ConfigMap `{{.WorkloadName}}-settings` holds the new address and the running
pods hold the old one. An environment variable is read once, when the container
starts, and changing a ConfigMap does not restart anything. The setting is
already right, so leave it as it is: the pods have to be replaced so that they
start with it.
