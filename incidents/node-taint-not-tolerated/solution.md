# Solution: node-taint-not-tolerated

## What happened

A node was reserved for {{.WorkloadName}} the usual way: a label
`dedicated={{.WorkloadName}}`, so that {{.WorkloadName}} can ask for it, and a
taint `dedicated={{.WorkloadName}}:NoSchedule`, so that nothing else lands on it.
The release added both halves to the Deployment, a `nodeSelector` for the label
and a toleration for the taint.

The toleration has the right key and value and the wrong effect, `NoExecute`. A
toleration only matches a taint when the key, the value and the effect all match,
so to the scheduler it is a toleration for some other taint. The selector rules
out the shared nodes, the taint rules out the reserved one, and the pod stays
Pending with no node left.

## Diagnosis path

```bash
kubectl -n {{.WorkloadNamespace}} get pods -o wide              # the new pod: Pending, NODE <none>
kubectl -n {{.WorkloadNamespace}} describe pod <new-pod>        # 1 node(s) didn't match Pod's node affinity/selector,
                                                                # 1 node(s) had untolerated taint {dedicated: {{.WorkloadName}}}
kubectl get nodes -L dedicated                                  # which node is reserved
kubectl describe nodes | grep -A1 -E '^(Name|Taints)'           # dedicated={{.WorkloadName}}:NoSchedule
kubectl -n {{.WorkloadNamespace}} get deploy {{.WorkloadName}} -o jsonpath='{.spec.template.spec.tolerations}{"\n"}'
```

The event prints the taint as `{dedicated: {{.WorkloadName}}}`, without its
effect, and the toleration has that same key and value. That is what makes it
look as if the scheduler ignores a correct setting. `kubectl describe node`
prints all three parts.

## Fix

Give the toleration the effect the taint has:

```bash
kubectl -n {{.WorkloadNamespace}} patch deploy {{.WorkloadName}} --type=json -p \
  '[{"op":"replace","path":"/spec/template/spec/tolerations/0/effect","value":"NoSchedule"}]'
kubectl -n {{.WorkloadNamespace}} rollout status deploy/{{.WorkloadName}}
kubectl -n {{.WorkloadNamespace}} get pods -o wide              # on the reserved node
```

If the app has other tolerations, use the position of the `dedicated` one in
place of `0`. `kubectl edit deploy {{.WorkloadName}} -n {{.WorkloadNamespace}}`
does the same by hand. Put the same change in the chart's values as well, or the
next release brings the mismatch back.

A toleration with no `effect` matches every effect of that key and value, which
is also right here and passes.

Verify with `labctl incident status`. The check needs the rollout complete,
every pod on the reserved node, and the node still tainted.

## The tempting wrong fixes

- **Removing the taint.** The pod starts, and so can every other pod in the
  cluster: the reservation is gone. The check fails it.
- **Dropping the `nodeSelector`.** The pod starts on a shared node, which is what
  the release was meant to end. The check fails it.
- **Tolerating everything** with a lone `operator: Exists`. It also tolerates the
  taints Kubernetes puts on a node that is failing or out of memory, so the pod
  stays there when it should move. The check fails it.
- **Setting `nodeName`.** It skips the scheduler and every check it makes. The
  check fails it.

## Selector and toleration do different jobs

| Setting | What it does | On its own |
|---|---|---|
| `nodeSelector` or node affinity | sends the pod to a node | the taint keeps it out |
| toleration | lets the pod onto a tainted node | the pod may still land anywhere else |

A dedicated node needs both.

The effects: `NoSchedule` stops new pods and leaves running ones,
`PreferNoSchedule` is only a preference, and `NoExecute` also evicts pods that
are already there. That is why the old pod may sit on the reserved node with no
toleration at all: it was there before the taint.

## Do this on your own cluster

```bash
kubectl get nodes -o custom-columns='NODE:.metadata.name,TAINTS:.spec.taints[*].key,EFFECTS:.spec.taints[*].effect'
```

## Real-world parallel

GPU nodes, spot nodes and nodes for one team are reserved like this, and each
cloud adds taints of its own. The mismatch is usually copied: a toleration from
another node pool, a taint that was changed from one effect to another, or
`operator: Equal` with a value nobody updated.
