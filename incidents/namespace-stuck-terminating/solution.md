# Solution: namespace-stuck-terminating

## What happened

Each preview environment has a `MockService` in its namespace, a custom resource
that asks the preview operator to run a mock of another team's service. The mock
itself runs in the shared namespace `preview-mocks`. So that no mock is left
behind, the operator puts a finalizer, `previews.example.com/remove-mock`, on
every MockService: Kubernetes keeps a deleted object until its finalizers are
gone, and the operator takes this one off after it has removed the mock.

The operator has since been uninstalled. When `preview-142` was deleted,
Kubernetes marked the MockService as deleted and waited for a controller that no
longer exists. A namespace is only removed once it is empty, so it stays
`Terminating`.

## Diagnosis path

```bash
kubectl get namespace preview-142                        # Terminating
kubectl get all -n preview-142                           # No resources found: only common kinds are listed
kubectl describe namespace preview-142                   # NamespaceContentRemaining: mockservices.previews.example.com has 1 resource instances
                                                         # NamespaceFinalizersRemaining: previews.example.com/remove-mock
kubectl get mockservices -n preview-142 -o yaml          # deletionTimestamp set, finalizers, status.instance
kubectl explain mockservice                              # what the finalizer is for
kubectl get deploy -A                                    # no preview operator
kubectl get deploy,svc -n preview-mocks                  # pr-142-inventory is still running
```

When a cluster's namespace conditions are not enough, this lists every object of
every kind in the namespace. It leaves out the kinds you may not read:

```bash
kubectl api-resources --verbs=list --namespaced -o name | xargs -n 1 kubectl get -n preview-142 --ignore-not-found --show-kind 2>/dev/null
```

## Fix

A finalizer is a promise of cleanup. Do the cleanup, then remove the promise:

```bash
kubectl -n preview-mocks delete deploy,svc pr-142-inventory
kubectl -n preview-142 patch mockservice inventory --type=merge -p '{"metadata":{"finalizers":null}}'
kubectl wait --for=delete namespace/preview-142 --timeout=60s
```

Verify with `labctl incident status`. The check needs the namespace gone, no
MockService left half deleted, the mock of preview-142 gone, and preview-150
still working.

If you took the finalizer off first, nothing is lost: the namespace goes, and the
mock it used is still in `preview-mocks` to be deleted.

After a fix like this one, say in the incident notes that the operator is still
missing. `preview-150` has the same finalizer, so its deletion will stick in the
same way until the operator is back.

## The tempting wrong fixes

- **Clearing the namespace's own finalizer** through its `/finalize` endpoint,
  which many answers on the web suggest. The namespace disappears and the
  MockService does not: it stays in the API server, in a namespace that does not
  exist, and the check fails it. It cannot be edited there either. To repair it,
  make the namespace again, patch the MockService, and delete the namespace:

  ```bash
  kubectl get mockservices -A
  kubectl create namespace preview-142
  kubectl -n preview-142 patch mockservice inventory --type=merge -p '{"metadata":{"finalizers":null}}'
  kubectl delete namespace preview-142
  ```

- **Removing the finalizer and stopping there.** The namespace goes and the mock
  keeps running, with nothing left that points to it. In a cloud account the
  same step leaves a load balancer or a disk you go on paying for. The check
  fails it.
- **Deleting the MockService definition.** It hangs for the same reason, and it
  would take the MockService of preview-150 with it.
- **Deleting the namespace again, or with `--force`.** It is already being
  deleted. The wait is the finalizer, not the request.

## Do this on your own cluster

Find namespaces that are stuck and what each one waits for:

```bash
kubectl get namespaces --field-selector status.phase=Terminating
kubectl get namespace <name> -o jsonpath='{range .status.conditions[?(@.status=="True")]}{.message}{"\n"}{end}'
```

A condition named `NamespaceDeletionDiscoveryFailure` is a different fault: an
API service is down, so Kubernetes cannot list what the namespace holds. Look for
`False` in `kubectl get apiservices`.

## Real-world parallel

It happens whenever an operator is uninstalled before the things it manages:
certificates, databases, cloud resources, service mesh gateways, GitOps
applications. Remove the custom resources first, wait for them to go, and remove
the operator last.
