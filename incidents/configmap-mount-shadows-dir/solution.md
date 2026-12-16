# Solution: configmap-mount-shadows-dir

## What happened

A teammate added a ConfigMap with a settings file and mounted it into the app at
`/app`. That is the directory the image keeps its program in and the working
directory the container starts in (`CMD ["./app"]`). A volume mounted at a path
replaces whatever the image had there, so inside the container `/app` now holds
only `config.yaml`, and `./app` does not exist.

The Deployment rolled out a new ReplicaSet. Its pod cannot start the program
(`exec: "./app": stat ./app: no such file or directory`), goes into
`StartError` or `RunContainerError` and then `CrashLoopBackOff`, and never
becomes Ready. The rollout waits for it, and the old pod stays up, so requests
still succeed. The only signs are the stuck rollout, the failing pod and the
`LabFaultContainerNotStarting` page. In this lab the app does not read the
settings file, so the file's content changes nothing the app does. The drill is
about the mount.

## Diagnosis path

```bash
kubectl -n {{.WorkloadNamespace}} rollout status deploy/{{.WorkloadName}}    # waiting for 1 old replicas to be terminated / updated
kubectl -n {{.WorkloadNamespace}} get pods                        # the new pod: not Ready, restarting
kubectl -n {{.WorkloadNamespace}} describe pod <new-pod>          # Events: ... exec: "./app": stat ./app: no such file or directory
kubectl -n {{.WorkloadNamespace}} rollout history deploy/{{.WorkloadName}} --revision=<new>
kubectl -n {{.WorkloadNamespace}} get deploy {{.WorkloadName}} -o jsonpath='{.spec.template.spec.volumes}{"\n"}{.spec.template.spec.containers[0].volumeMounts}{"\n"}'
```

The old ReplicaSet's pod still has the program (`kubectl exec <old-pod> -- ls /app`
shows `app`). The new revision adds a `settings` volume from the
`{{.WorkloadName}}-settings` ConfigMap, mounted at `/app`. Logs are empty, because the
program never ran.

## Fix

Deliver the file without covering the directory. Mount the single key with
`subPath`:

```bash
kubectl -n {{.WorkloadNamespace}} patch deploy {{.WorkloadName}} --type=json -p \
  '[{"op":"replace","path":"/spec/template/spec/containers/0/volumeMounts/0","value":{"name":"settings","mountPath":"/app/config.yaml","subPath":"config.yaml","readOnly":true}}]'
kubectl -n {{.WorkloadNamespace}} rollout status deploy/{{.WorkloadName}}
kubectl -n {{.WorkloadNamespace}} exec deploy/{{.WorkloadName}} -- ls /app
```

`/app` lists `app` and `config.yaml`. The same result comes from mounting the
whole ConfigMap at a directory of its own, such as `/etc/{{.WorkloadName}}`, and pointing
the app at the file there. A `subPath` mount does not follow later changes to
the ConfigMap, so a pod must be restarted to pick up an edit; a directory mount
does.

Verify with `labctl incident status`. The check needs the rollout complete,
every pod answering `/health`, the ConfigMap still mounted into the container
with its file present and equal to the ConfigMap's content, and the file the
image keeps in `/app` still visible.

## The tempting wrong fixes

- **Deleting the volume mount.** The pod starts, but the settings are no longer
  delivered: the check fails it, because the change was needed.
- **Deleting the ConfigMap.** The pods stop starting for a different reason (the
  volume cannot be filled), or the settings are gone: the check fails it.
- **Scaling to zero.** Nothing is left to fail, and nothing serves: the check
  fails it.
- **Overriding the container's command** so something else runs. The pod can
  become Ready, but the program is still hidden: the check looks inside the pod
  for the image's file and fails it.
- **Deleting the failing pod.** The ReplicaSet makes the same pod again.

## Do this on your own cluster

To reproduce it, mount any ConfigMap over the directory an image keeps its files in:

```bash
kubectl -n {{.WorkloadNamespace}} create configmap {{.WorkloadName}}-settings --from-literal=config.yaml='log_level: info'
kubectl -n {{.WorkloadNamespace}} patch deploy {{.WorkloadName}} --type=json -p \
  '[{"op":"add","path":"/spec/template/spec/volumes","value":[{"name":"settings","configMap":{"name":"{{.WorkloadName}}-settings"}}]},{"op":"add","path":"/spec/template/spec/containers/0/volumeMounts","value":[{"name":"settings","mountPath":"/app"}]}]'
```

## Real-world parallel

The same thing happens with a ConfigMap mounted at `/etc/nginx`, `/etc/ssl/certs`,
`/usr/share/...` or an app's own `conf.d`: the file you wanted arrives and every
file the image shipped there disappears. The symptom depends on what lived in
the directory: a missing binary and a crash at start, missing certificates and
failing TLS calls, or a web server that starts with no mime types. The habit
that prevents it is to mount a single file with `subPath`, or to mount the
ConfigMap in a directory that holds nothing else.
