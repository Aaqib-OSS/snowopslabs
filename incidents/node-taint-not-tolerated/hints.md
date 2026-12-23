# Hints: node-taint-not-tolerated

## Hint 1
The scheduler looked at every node and wrote down why it ruled each one out. Read
the Events at the end of `kubectl describe pod <pending pod> -n
{{.WorkloadNamespace}}` and count: how many nodes were ruled out, and for which
reasons? The release means to stay off the shared nodes. Which reason would its
author not expect?

## Hint 2
The pod asks for the reserved node and is not let in. Two settings have to agree:
the taint on the node, and the toleration in the pod. Put them side by side:
`kubectl describe nodes | grep -A1 -E '^(Name|Taints)'` and
`kubectl get deploy {{.WorkloadName}} -n {{.WorkloadNamespace}} -o jsonpath='{.spec.template.spec.tolerations}'`.
A taint has three parts, and the scheduler's message prints only two of them.

## Hint 3
Key and value match; the effect does not. The node is tainted with `NoSchedule`
and the toleration in the Deployment is for `NoExecute`, which is a different
taint as far as the scheduler is concerned. The node is right, so leave it as it
is, and change the toleration in the `{{.WorkloadName}}` Deployment.
