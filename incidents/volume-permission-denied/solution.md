# Solution: volume-permission-denied

## What happened

The release adds a container, `archiver`, that writes to the claim
`{{.WorkloadName}}-archive`, mounted at `/var/lib/archive`. The old archive was
restored to that claim before the release went out, by a pod that ran as root.
That left the directory owned by `root:root` with mode `755`: root can write
there, and everybody else can only read.

`archiver` runs as user 10001, so every write fails with `Permission denied`.
The process carries on and tries again, which is why the container is Running
with no restarts. Its readiness probe wants a recent write and never sees one.
A pod is Ready only when all its containers are, so the app's own container is
fine and still gets no requests.

The release uses the `Recreate` strategy, because one volume should not be used
by two releases at a time. The old pod went away before the new one started, so
nothing serves.

Nothing in the pod spec tells Kubernetes who should be able to write to the
volume: it has no `fsGroup`.

## Diagnosis path

```bash
kubectl -n {{.WorkloadNamespace}} get pods                                            # 1/2 Running, 0 restarts
kubectl -n {{.WorkloadNamespace}} logs deploy/{{.WorkloadName}} -c archiver --tail=3  # can't create /var/lib/archive/last-write: Permission denied
kubectl -n {{.WorkloadNamespace}} exec deploy/{{.WorkloadName}} -c archiver -- id     # uid=10001 gid=10001
kubectl -n {{.WorkloadNamespace}} exec deploy/{{.WorkloadName}} -c archiver -- ls -lan /var/lib/archive
kubectl -n {{.WorkloadNamespace}} get deploy {{.WorkloadName}} -o jsonpath='{.spec.template.spec.securityContext}'
```

`Permission denied` always has two sides: who is asking, and what the file
allows. `id` gives the first and `ls -lan` the second. Here they are user 10001
and `drwxr-xr-x 0 0`.

A read-only mount looks similar and says something else: `Read-only file
system`. That is a mount option, and no owner or mode changes it.

## Fix

Give the pod an `fsGroup`. When the kubelet mounts the volume it changes the
group of everything on it to that number, makes it writable for the group, and
adds the group to every container in the pod:

```bash
kubectl -n {{.WorkloadNamespace}} patch deploy {{.WorkloadName}} --type=strategic \
  -p '{"spec":{"template":{"spec":{"securityContext":{"fsGroup":10001}}}}}'
kubectl -n {{.WorkloadNamespace}} rollout status deploy/{{.WorkloadName}}
```

Look at the directory again: it is now `drwxrwsr-x 0 10001`. The owner is still
root and the group is the archiver's. `fsGroup` belongs to the pod's
`securityContext`; a container's `securityContext` has no such field.

An init container that sets the owner works too, and is the way out for a volume
type that `fsGroup` does nothing for:

```yaml
initContainers:
  - name: archive-owner
    image: busybox:1.36
    command: ["chown", "-R", "10001:10001", "/var/lib/archive"]
    securityContext:
      runAsUser: 0
      runAsNonRoot: false
    volumeMounts:
      - name: archive
        mountPath: /var/lib/archive
```

It runs as root for a moment, and the container that keeps running does not.

Verify with `labctl incident status`. The check writes a file through the
running `archiver` and needs the restored archive to be there still.

## The tempting wrong fixes

- **Running the archiver as root.** The writes work, and a bug in that container
  now has root's access to everything it mounts. The check fails it.
- **Making it privileged.** That gives access to the node's devices and does not
  help a user that is not root. The check fails it.
- **Swapping the claim for an `emptyDir`.** Kubernetes makes that directory
  writable for everybody, and deletes it with the pod. The check fails it.
- **Making the claim again.** A new volume starts empty and writable, and the
  restored archive is gone. The check fails it.
- **Rolling back.** The app serves again, which can be the right first move in an
  outage. The release still has to go out, so the check fails it.
- **`chmod 777`.** It works and the check passes it. It also lets every user in
  every pod that mounts the volume change the archive.

## After the fix

- **Put `fsGroup` in the chart**, next to `runAsUser`. A pod with a volume and a
  user that is not root needs both.
- **Large volumes.** By default the kubelet goes through every file at each
  mount, which can hold up a pod for minutes. `fsGroupChangePolicy:
  OnRootMismatch` skips that when the top directory is already right.
- **Know your volume type.** The kubelet applies `fsGroup` to block volumes and
  to `local` ones, and never to `hostPath`. NFS and other shared filesystems
  usually need the owner set on the server. kind's default class makes
  `hostPath` volumes, so this release's claim asks for a `local` one with the
  annotation `volumeType: local`.
- **`local` volumes and rolling updates.** The kubelet sets the group of a
  `local` volume only when no other pod on the node has it mounted. With a
  rolling update the old pod often still does, the new pod gets the event
  `AlreadyMountedVolume`, and the fix seems to do nothing.

## Do this on your own cluster

List the pods that mount a claim and set no `fsGroup`. Each works only as long
as the volume's owner happens to be right:

```bash
kubectl get pods -A -o json | jq -r '.items[]
  | select(any(.spec.volumes[]?; .persistentVolumeClaim))
  | select(.spec.securityContext.fsGroup == null)
  | "\(.metadata.namespace)/\(.metadata.name)"'
```

## Real-world parallel

This shows up when an image moves from root to a user of its own, and when data
is copied or restored to a new volume by a job that runs as root. The first
release on an empty volume often works, because some provisioners make new
directories writable for everybody. Charts for databases such as PostgreSQL
carry both ways out for this reason: an `fsGroup`, and an optional init
container that sets the owner.
