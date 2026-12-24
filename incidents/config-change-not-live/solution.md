# Solution: config-change-not-live

## What happened

{{.WorkloadName}} reads the address of the pricing service from the ConfigMap
`{{.WorkloadName}}-settings`, through the environment variable `UPSTREAM_URL`.
The pricing team moved from the Service `pricing` to `pricing-v2` and removed the
old one. The ConfigMap was updated correctly, and nothing else happened.

Kubernetes fills in environment variables once, when it starts a container. A
later change to the ConfigMap does not reach a running process, and it does not
start a rollout, because the Deployment itself did not change: it still says
"read this key from that ConfigMap". So the pods kept the address they started
with, and every request that needed a price failed with a 502.

## Diagnosis path

```bash
kubectl -n {{.WorkloadNamespace}} logs deploy/{{.WorkloadName}} --tail=5            # lookup pricing....: no such host
kubectl -n {{.WorkloadNamespace}} get svc                                           # pricing-v2, and no pricing
kubectl -n {{.WorkloadNamespace}} set env deploy/{{.WorkloadName}} --list           # UPSTREAM_URL from configmap {{.WorkloadName}}-settings
kubectl -n {{.WorkloadNamespace}} get configmap {{.WorkloadName}}-settings -o yaml  # pricing-v2: correct
kubectl -n {{.WorkloadNamespace}} exec deploy/{{.WorkloadName}} -- printenv UPSTREAM_URL   # pricing: what the pod runs with
```

The last two lines are the whole incident. The ConfigMap is what the next pod
will get. `printenv` in the pod is what this one got.

## Fix

Replace the pods:

```bash
kubectl -n {{.WorkloadNamespace}} rollout restart deploy/{{.WorkloadName}}
kubectl -n {{.WorkloadNamespace}} rollout status deploy/{{.WorkloadName}}
```

`rollout restart` starts new pods before it stops the old ones, so it is safe
while the app serves traffic. Deleting the pods works too, with a gap while the
new ones start.

Verify with `labctl incident status`. The check needs requests to succeed, the
address to come from a ConfigMap, and every running pod to have the value the
ConfigMap holds.

## The tempting wrong fixes

- **Editing the ConfigMap again.** It is already right, and one more edit
  reaches the pods no more than the first did.
- **Putting the old address back.** That undoes the move, and the old Service is
  gone. The check fails it.
- **Bringing the old Service back.** Requests work, and the pods still run a
  setting nobody can see in the ConfigMap. The check fails it.
- **Typing the address into the Deployment** with `kubectl set env`. It starts a
  rollout, so it works today, and from then on the ConfigMap is ignored. The
  check fails it.

## Do this on your own cluster

Two ways to make a changed setting a rollout, so nobody has to remember the
restart:

- **A checksum in the pod template.** With Helm, add
  `checksum/config: {{ include (print $.Template.BasePath "/configmap.yaml") . | sha256sum }}`
  to the pod annotations. A changed ConfigMap changes the template, and that
  starts a rollout.
- **A new name for each version.** Kustomize's `configMapGenerator` adds a hash
  to the ConfigMap's name and updates the reference, so a rollback brings the old
  settings back too.

A ConfigMap mounted as a volume does follow a change, within about a minute, but
only an app that reads the file again notices. A `subPath` mount never follows.

## Real-world parallel

It is the most common way a correct change does nothing: a rotated password, a
feature flag, a new endpoint. It also shows up late. A pod that restarts for
another reason a week later picks the change up, so an app can have some pods on
the old value and some on the new one, and a setting that was wrong all along
breaks on a day when nobody changed anything.
