# Hints: hpa-not-scaling

## Hint 1
The app is fine, so ask the autoscaler. `kubectl get hpa -n
{{.WorkloadNamespace}}` shows what it reads next to what it aims for. Compare
the two halves of the TARGETS column. Is it deciding that no more pods are
needed, or not deciding at all?

## Hint 2
`<unknown>` means it has no number to act on. `kubectl describe hpa
{{.WorkloadName}} -n {{.WorkloadNamespace}}` says why under Conditions and
Events: read the `ScalingActive` line to the end. `kubectl top pod -n
{{.WorkloadNamespace}}` does show CPU use, so the metrics are there. The target is
a percentage. What is it a percentage of?

## Hint 3
The target is a percentage of the container's CPU request, and today's release
removed the request, and the limit with it. `kubectl rollout history
deploy/{{.WorkloadName}} -n {{.WorkloadNamespace}}` lists the releases, and
`--revision=<n>` prints the one before with the values it had. Put the request
back in the Deployment. Pods added by hand, or with a higher `minReplicas`, leave
the autoscaler as blind as it is now.
