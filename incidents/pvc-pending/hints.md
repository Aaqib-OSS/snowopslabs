# Hints: pvc-pending

## Hint 1
A pod with no node has no logs and no restarts, because no container was ever
created. What you do have is the scheduler's own explanation. Find the pod that
is Pending with `kubectl get pods -n {{.WorkloadNamespace}}`, then read the
Events at the end of `kubectl describe pod <pod> -n {{.WorkloadNamespace}}`. Is
the scheduler short of CPU or memory, or is it waiting for something else?

## Hint 2
The scheduler will not place the pod until the storage it asks for exists. The
release added a PersistentVolumeClaim, and a claim keeps events of its own:
`kubectl get pvc -n {{.WorkloadNamespace}}` shows its STATUS, and
`kubectl describe pvc <claim> -n {{.WorkloadNamespace}}` says why it is not
Bound. Who was asked to make the volume?

## Hint 3
The claim `{{.WorkloadName}}-uploads` names a StorageClass this cluster does not
have; compare it with `kubectl get storageclass`. The class of a claim cannot be
edited after it is created. This claim never got a volume, so there is no data
in it to lose: it can be made again, with a class that exists here or with none,
which means the cluster's default.
