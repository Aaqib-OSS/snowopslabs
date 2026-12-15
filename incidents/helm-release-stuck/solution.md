# Solution: helm-release-stuck

## What happened

A deploy of {{.WorkloadName}} was cancelled after Helm had recorded the upgrade. Helm
stores each revision of a release as a Secret named
`sh.helm.release.v1.<release>.v<N>` in the release's namespace, and writes the
new revision as `pending-upgrade` before it touches the cluster. The job died
before Helm could mark it `deployed` or `failed`, so the new revision sits in
`pending-upgrade` for good. The pods are untouched and keep serving the previous
version.

Helm takes a pending revision to mean another operation is running, and refuses
every later install, upgrade or rollback-by-upgrade:

```
Error: UPGRADE FAILED: another operation (install/upgrade/rollback) is in progress
```

Nothing in Kubernetes reports this. No pod is unhealthy and no event is raised.
The only place it shows is in Helm's own records. `helm list` shows only
deployed and failed releases by default, so use `helm history` or
`helm list --all`.

## Diagnosis path

```bash
helm -n {{.WorkloadNamespace}} status {{.WorkloadName}}              # STATUS: pending-upgrade
helm -n {{.WorkloadNamespace}} history {{.WorkloadName}}             # the last revision is pending-upgrade, the one before it deployed
kubectl -n {{.WorkloadNamespace}} get secret -l owner=helm,name={{.WorkloadName}}   # one Secret per revision, with its status as a label
```

## Fix

Roll the release back to the last revision that was deployed. The rollback is
recorded as a new revision, so the history stays whole:

```bash
helm -n {{.WorkloadNamespace}} history {{.WorkloadName}}             # note the last revision with STATUS deployed, N
helm -n {{.WorkloadNamespace}} rollback {{.WorkloadName}} N
helm -n {{.WorkloadNamespace}} status {{.WorkloadName}}              # STATUS: deployed
```

The unfinished revision stays in `helm history` as `pending-upgrade`, but it is
no longer the latest, and the next `labctl app deploy {{.WorkloadName}}` goes
through.

Alternatively, remove only the pending revision's Secret. The deployed revision
before it becomes the latest again:

```bash
kubectl -n {{.WorkloadNamespace}} get secret -l owner=helm,name={{.WorkloadName}},status=pending-upgrade
kubectl -n {{.WorkloadNamespace}} delete secret sh.helm.release.v1.{{.WorkloadName}}.v<pending revision>
helm -n {{.WorkloadNamespace}} status {{.WorkloadName}}              # STATUS: deployed
```

Never delete the deployed revision's Secret.

## What not to do

`helm uninstall` followed by an install makes the release deployed again and
throws away every revision, with the values each one was deployed with. Deleting
every release Secret does the same. The detection check looks for the history
that existed before the fault, so neither passes.

## Real-world parallel

A CI runner killed in the middle of `helm upgrade` is the usual cause, along
with a `--timeout` shorter than the rollout. The same state follows a
`helm install` that is interrupted (`pending-install`). The habit worth
building is to read `helm history` before reaching for `--force` or an
uninstall.
