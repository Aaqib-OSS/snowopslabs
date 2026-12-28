# Solution: hpa-not-scaling

## What happened

The autoscaler's target is a percentage: keep average CPU use at so many percent
of what each pod **requests**. A release then removed the CPU request, and the
CPU limit, from {{.WorkloadName}}'s container. CPU use is still measured, but
there is nothing to take a percentage of, so the HorizontalPodAutoscaler cannot
work out a replica count. When it cannot, it does the safe thing and changes
nothing: the count stays where it was, however high the load goes.

Nothing about the app is broken, which is why no pod shows a problem. The only
object that knows is the autoscaler.

## Diagnosis path

```bash
kubectl -n {{.WorkloadNamespace}} get hpa
# NAME    REFERENCE            TARGETS              MINPODS   MAXPODS   REPLICAS
# …       Deployment/…         cpu: <unknown>/40%   1         5         1
kubectl -n {{.WorkloadNamespace}} describe hpa {{.WorkloadName}}
# ScalingActive  False  FailedGetResourceMetric  … failed to get cpu utilization:
#                       missing request for cpu in container … of Pod …
kubectl -n {{.WorkloadNamespace}} top pod                       # the use is measured
kubectl -n {{.WorkloadNamespace}} get deploy {{.WorkloadName}} \
  -o jsonpath='{.spec.template.spec.containers[0].resources}{"\n"}'   # no cpu in it
```

`<unknown>` for the first half minute after a rollout is normal, while the new pod
has no sample yet. Here it stays, and the message names the reason.

## Fix

Find what the container asked for before the release, and put it back:

```bash
kubectl -n {{.WorkloadNamespace}} rollout history deploy/{{.WorkloadName}}
kubectl -n {{.WorkloadNamespace}} rollout history deploy/{{.WorkloadName}} --revision=<the one before>
kubectl -n {{.WorkloadNamespace}} set resources deploy/{{.WorkloadName}} --requests=cpu=50m --limits=cpu=200m
kubectl -n {{.WorkloadNamespace}} get hpa -w                    # a percentage, then more replicas
```

`50m` and `200m` are what the lab's own apps ship with. `kubectl rollout undo
deploy/{{.WorkloadName}} -n {{.WorkloadNamespace}}` puts the old values back as
well, and so does deploying the app's chart again. Put the request in the chart's
values too, or the next release removes it again.

The value matters. Utilization is use divided by request, so a request far above
what the app needs makes the percentage small, and the autoscaler reads its
metric and still never adds a pod. A target raised out of reach does the same.
The check compares both with what a pod used when the traffic went up.

Verify with `labctl incident status`. The check needs an autoscaler that reads
CPU and has scaled the app on it, with the minimum it had. That takes about a
minute after the rollout, while the incident's traffic runs.

## The tempting wrong fixes

- **Scaling the Deployment by hand.** It adds the pods this load needs and none
  for the next one. The autoscaler is still blind, so nobody takes them away
  afterwards either. The check fails it.
- **Raising `minReplicas`.** The same fixed count, written in another place, and
  paid for at night as well. The check fails it.
- **Deleting the autoscaler.** The error goes away and so does the scaling. The
  check fails it.

## Why the limit is part of it

When a container has a CPU limit and no request, Kubernetes sets the request to
the limit. Removing only the request would have left the autoscaler working, with
a different denominator: use would be compared with the limit, and it would scale
much later than before. It is a quieter version of the same mistake.

Every container in the pod counts. One sidecar with no CPU request is enough to
stop an autoscaler that uses a `Resource` CPU percentage, and a `ContainerResource`
metric, which looks at one named container, is the way around it. A target of
type `AverageValue` (so many millicores a pod) needs no request at all.

## Do this on your own cluster

Any autoscaler that is not working says so in its conditions:

```bash
kubectl get hpa -A -o custom-columns='NS:.metadata.namespace,NAME:.metadata.name,ACTIVE:.status.conditions[?(@.type=="ScalingActive")].status,WHY:.status.conditions[?(@.type=="ScalingActive")].reason'
```

`ScalingDisabled` only means the workload is scaled to zero.

## Real-world parallel

Requests get lost when a values file is reorganised, when a sidecar is added
without any, or when a policy to drop CPU limits is applied to the whole
`resources` block. Nothing fails that day. It shows on the next busy one, so alert
on `kube_horizontalpodautoscaler_status_condition{condition="ScalingActive",status="false"}`
rather than wait for latency to tell you.
