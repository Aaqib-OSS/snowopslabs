# Hints: configmap-mount-shadows-dir

## Hint 1
The change did not go live, but users see no errors, so an older pod is still
answering. Compare what the Deployment wants with what runs:
`kubectl rollout status deploy/{{.WorkloadName}} -n {{.WorkloadNamespace}}` and
`kubectl get pods -n {{.WorkloadNamespace}}`. Read the STATUS of the newest pod,
then `kubectl describe pod` on it and read the Events. What does the runtime say
it could not do?

## Hint 2
The event names a file the container was told to run and cannot find, yet the
same image runs fine in the old pod. Something in the new pod's spec differs.
Compare the two revisions:
`kubectl rollout history deploy/{{.WorkloadName}} -n {{.WorkloadNamespace}} --revision=<n>`, or read
`volumes` and `volumeMounts` in `kubectl get deploy {{.WorkloadName}} -n {{.WorkloadNamespace}} -o yaml`. A volume mounted at a path replaces
everything the image has there.

## Hint 3
The new volume is a ConfigMap mounted at the directory the image keeps its
program in, so the program is hidden behind a directory that holds only the
settings file. The settings are needed, so keep them. Change the mount of the
Deployment so that only the file lands in that directory (`subPath`), or mount
the ConfigMap at a directory of its own. Then check the pod:
`kubectl exec <pod> -- ls /app`.
