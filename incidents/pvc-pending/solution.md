# Solution: pvc-pending

## What happened

The release added a PersistentVolumeClaim, `{{.WorkloadName}}-uploads`, and
mounted it at `/var/lib/uploads`. The claim asks for a StorageClass by name, and
that name belongs to another cluster: `gp3` is what Amazon EKS clusters call
their usual disk. This cluster has no class of that name, so nothing creates a
volume and the claim stays `Pending`.

A pod cannot be placed until its claims can be, so the scheduler leaves the new
pod `Pending` too. No node takes it, no image is pulled and no container is
created, which is why there are no logs and no restarts. The rolling update
keeps the old pod until the new one is Ready, so users see nothing.

## Diagnosis path

```bash
kubectl -n {{.WorkloadNamespace}} get pods                                   # the new pod: Pending, 0 restarts
kubectl -n {{.WorkloadNamespace}} describe pod <new-pod>                     # Events: pod has unbound immediate PersistentVolumeClaims
kubectl -n {{.WorkloadNamespace}} get pvc                                    # {{.WorkloadName}}-uploads  Pending  gp3
kubectl -n {{.WorkloadNamespace}} describe pvc {{.WorkloadName}}-uploads     # storageclass.storage.k8s.io "gp3" not found
kubectl get storageclass                                                     # what this cluster has
```

Follow the chain one object at a time: the Deployment waits for a pod, the pod
waits for a claim, and the claim waits for a class. Each object's events name
the next one.

The event on the pod looks like the one for a pod that asks for too much CPU:
both start with `0/2 nodes are available`. The rest of the line is what tells
them apart.

## Fix

The obvious edit is refused, because the class of a claim is fixed when it is
created:

```text
spec: Forbidden: spec is immutable after creation except resources.requests and volumeAttributesClassName for bound claims
```

Make the claim again. That is safe here because it never got a volume. On a
claim that is `Bound`, deleting it can delete the data, so check STATUS first.

```bash
kubectl -n {{.WorkloadNamespace}} delete pvc {{.WorkloadName}}-uploads
kubectl -n {{.WorkloadNamespace}} apply -f - <<'YAML'
apiVersion: v1
kind: PersistentVolumeClaim
metadata:
  name: {{.WorkloadName}}-uploads
spec:
  accessModes: [ReadWriteOnce]
  resources:
    requests:
      storage: 1Gi
YAML
kubectl -n {{.WorkloadNamespace}} rollout status deploy/{{.WorkloadName}}
```

With no `storageClassName` the claim gets the cluster's default class, so the
same manifest works in every cluster that has one. The waiting pod is picked up
by itself: there is no need to delete it.

A default class often shows `WaitForFirstConsumer` in
`kubectl get storageclass`. Its claims stay `Pending` until a pod uses them, so
a `Pending` claim alone is not a fault. Its events are: `waiting for first
consumer` is normal, `storageclass ... not found` is not.

Verify with `labctl incident status`. The check needs the rollout complete and a
`Bound` claim mounted at `/var/lib/uploads`. A new claim under another name
passes, and so does creating a StorageClass with the missing name.

## The tempting wrong fixes

- **Rolling back, or removing the volume.** The rollout completes and the
  release has nowhere to keep its uploads. The check fails it.
- **Swapping the claim for an `emptyDir`.** The pod starts, and every upload is
  lost when it is replaced. The check fails it.
- **Deleting the Pending pod.** The ReplicaSet makes the same pod again.
- **Adding a node.** The scheduler has room; it is waiting for storage.

## After the fix

- **Fix the manifest too.** The release still names the old class, and applying
  it again is refused, because the class of a claim cannot change. Leave the
  class out of the manifest, or set it per environment.
- **Look at the access mode before the next release.** `ReadWriteOnce` lets one
  node use the volume at a time. On a cloud disk, a rolling update that puts the
  new pod on another node waits for the old pod to let go, which it never does:
  `Multi-Attach error for volume`. A workload with one such disk wants the
  `Recreate` strategy, or a StatefulSet.

## Do this on your own cluster

List every claim that is waiting, with the class it asked for, and compare it
with the classes you have:

```bash
kubectl get pvc -A | grep -v Bound
kubectl get storageclass
```

## Real-world parallel

This is what moving a chart between clusters looks like: `gp3` on Amazon EKS,
`premium-rwo` on Google GKE, `managed-csi` on Azure AKS, `local-path` on k3s.
Many charts leave the class empty for this reason. A cluster with no default
class fails the same way with a different event, `no persistent volumes
available for this claim and no storage class is set`.
