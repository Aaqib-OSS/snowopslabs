# Hints: volume-permission-denied

## Hint 1
Running and Ready are different columns. `kubectl get pods -n
{{.WorkloadNamespace}}` shows how many of the pod's containers are ready, and
`kubectl describe pod <pod> -n {{.WorkloadNamespace}}` shows which one is not
and what its readiness probe looks for. Then read what that container says:
`kubectl logs <pod> -c <container> -n {{.WorkloadNamespace}}`.

## Hint 2
The disk is there and mounted, so this is about who may write to it. Compare
the two sides from inside the container: `kubectl exec <pod> -c archiver -n
{{.WorkloadNamespace}} -- id` says who the process is, and the same command with
`ls -lan /var/lib/archive` says who owns the directory and what everybody else
may do there. The test environment's disk was empty and new. What was done to
this one first?

## Hint 3
The restore ran as root, so the directory belongs to root and the archiver's
user, 10001, may only read it. The archiver is right not to be root. Either the
pod's `securityContext` asks Kubernetes to give the volume a group the
container belongs to (look for the field that ends in `Group` and exists for a
pod only), or something that runs as root before the archiver hands the
directory over.
