# Solution: exec-format-error

## What happened

A new {{.WorkloadName}} release was built for a different CPU architecture than
the cluster's nodes. In most labs that is an `amd64` binary on `arm64` nodes, or
the reverse; where the lab's Docker emulates that architecture (Colima and Docker
Desktop register qemu for it), the release uses one the nodes cannot run at all,
such as `riscv64`. The
image looks normal and pulls fine, but the kernel cannot execute the binary
inside it. The container exits before the app starts, so the new pod loops in
CrashLoopBackOff and the rollout never finishes. The old ReplicaSet keeps its
pod, so users are still served, which is why this surfaces as a release that
will not go out and a crash-loop alert, not an outage.

## Diagnosis path

```bash
kubectl rollout status deploy/{{.WorkloadName}} -n {{.WorkloadNamespace}}     # waits, never completes
kubectl get pods -n {{.WorkloadNamespace}}                          # the new pod: CrashLoopBackOff
kubectl describe pod -n {{.WorkloadNamespace}} <new-pod>            # Last State, exit code, Events
kubectl logs -n {{.WorkloadNamespace}} <new-pod> --previous         # exec ./app: exec format error
kubectl get nodes -L kubernetes.io/arch                             # the architecture the nodes run
kubectl get deploy {{.WorkloadName}} -n {{.WorkloadNamespace}} -o jsonpath='{.spec.template.spec.containers[0].image}'
```

The error comes from the kernel, not the app: there is no application log
because the application never ran. Comparing the node architecture with the
binary's architecture is the step that explains it.

## Fix

Roll back to the release that ran:

```bash
kubectl -n {{.WorkloadNamespace}} rollout undo deploy/{{.WorkloadName}}
kubectl -n {{.WorkloadNamespace}} rollout status deploy/{{.WorkloadName}}
```

or set the previous tag explicitly (the old ReplicaSet names it):

```bash
kubectl -n {{.WorkloadNamespace}} rollout history deploy/{{.WorkloadName}}
kubectl -n {{.WorkloadNamespace}} get rs -o custom-columns=NAME:.metadata.name,IMAGE:.spec.template.spec.containers[0].image
kubectl -n {{.WorkloadNamespace}} set image deploy/{{.WorkloadName}} {{.WorkloadName}}=<previous-image>
```

Deleting the crashing pod, pausing the rollout or scaling to zero hides the
symptom and fails the check. A rebuilt image for the right architecture under
the same tag, followed by `kubectl rollout restart`, is also a fix.

## Real-world parallel

The usual cause is an image built on a laptop with Apple silicon (`arm64`) and
pushed to a cluster of `amd64` nodes, or a CI runner of one architecture
feeding a fleet of the other. The fix is to build for the platforms the
cluster runs, with `docker buildx`:

```bash
docker buildx build --platform linux/amd64,linux/arm64 -t registry.example.com/app:1.8.4 --push .
```

That pushes one tag whose manifest list holds an image per architecture, and
each node pulls the one that matches. Guard rails: build multi-platform images
in CI, and gate the rollout with `kubectl rollout status` so a release that
never becomes available fails the pipeline.
