# Hints: helm-release-stuck

## Hint 1
The app is fine and nothing is crashing, so look at the tool that refuses to
deploy, not at the pods. The error says another operation is in progress. Ask
Helm what it thinks the release is doing right now.

## Hint 2
`helm -n {{.WorkloadNamespace}} status {{.WorkloadName}}` shows the state of the release's latest
revision, and `helm -n {{.WorkloadNamespace}} history {{.WorkloadName}}` lists every revision with its
status and description. One revision is in a state no running `helm` explains.
Helm refuses a new upgrade while the latest revision is pending.

## Hint 3
The latest revision is `pending-upgrade`: an upgrade was recorded and never
finished, so nothing will ever move it on. Get the release back to `deployed`
without losing the revisions before it: `helm rollback` to the last revision
that was deployed. Each revision is a single Secret of type `helm.sh/release.v1`
in the namespace; removing only the pending one is the other way out.

Do not uninstall the release. That throws away the history you are meant to
keep.
