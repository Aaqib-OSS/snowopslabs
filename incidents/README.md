# Incidents: Fault Library

Realistic, **reversible** production faults for game days, on-call practice
and the timed [challenges](../challenges/README.md). Inject one, watch the lab break, practice
diagnosing it, fix it, and let the detection check confirm you actually
fixed it. The commands are in the
[CLI reference](../docs/reference/cli/incidents.md), and the learner-facing
catalog is the [fault library](../docs/incidents.md).

## The contract

Every fault is a directory `incidents/<name>/` with:

| File | Purpose |
|------|---------|
| `fault.yaml` | Metadata + the **detection check** (passes ⇔ the fault is RESOLVED) |
| `inject.sh` | Breaks the lab. Idempotent: re-running while injected is a no-op. |
| `resolve.sh` | The escape hatch. Always restores the lab, even after a partial manual fix. Also runs after a hand fix passes `status`, to remove the alert rule and the fault's record, so it must change nothing that is already fixed. |
| `hints.md` | Progressive hints, one `## Hint N` section each (revealed by `labctl incident hint`) |
| `solution.md` | Full diagnosis + fix walkthrough (spoiler - `labctl incident solution`) |
| `alerts/rule.yaml` | Required iff `expectAlert` is set: the PrometheusRule that fires the page (armed by `inject.sh`, disarmed by `resolve.sh`) |
| `manifests/`, `checks/` | Optional supporting files |

A fault that lacks a required file, or the detection script its `fault.yaml`
names, does not load. `labctl validate` reports each missing file by path.

Every fault also has tests in `src/test/shell/`: its detection check in
`incident_checks.bats` and its `inject.sh` and `resolve.sh` in
`incident_faults.bats`. See [Testing a fault](#testing-a-fault).

### fault.yaml

```yaml
name: crashloop-bad-config        # must match the directory name
verified: true                    # optional: confirmed end-to-end on a fresh cluster (else unverified)
displayName: "CrashLoop: a bad config value takes the app down"
description: "What the victim experiences, not how it's injected"
category: workload                # workload | network | resources | storage | config
severity: high                    # low | medium | high
track: kubernetes                 # kubernetes | cicd | iac; default kubernetes
level: beginner                   # beginner | intermediate | advanced; default intermediate
minutes: 15                       # expected time from inject to resolved; optional
requires: [k8s]                   # targets it needs; default [k8s]
target:                           # templatable - see "Targeting a workload"
  namespace: "{{.WorkloadNamespace}}"
  workload: "{{.WorkloadName}}"
prerequisites:
  apps: ["{{.WorkloadName}}"]     # the bound workload must exist; gated before injection
  # scenarios: [gitops-cicd]      # optional: scenarios that must be active first
detection:                        # same schema as scenario checks
  name: rollout-healthy           # PASSES when the fault is RESOLVED
  type: script                    # http | kubectl | promql | script
  script: checks/resolved.sh
  timeoutSeconds: 30
expectAlert: LabFaultCrashLoop    # optional: this alert should page

references:                       # optional: upstream docs for the fix
  - label: "Kubernetes - Debug a CrashLooping pod"
    url: "https://kubernetes.io/docs/tasks/debug/debug-application/"
    note: "Optional context."
snippets:                         # optional: applyable diagnose/remediate manifests
  - label: "Restore the PORT setting"
    description: "Strategic-merge patch that undoes the fault."
    yaml: |                       # inline manifest, OR `path: manifests/fix.yaml`
      spec:
        template:
          spec:
            containers:
              - name: go-api
                env:
                  - name: PORT
                    value: "8080"
```

### Requiring targets

`requires` lists the targets the fault needs, and defaults to `[k8s]`.
`labctl incident inject` checks that each one is ready first and stops with
what to run when one is not. The `detection` check takes an optional `target:`
like any check. To run `inject.sh` or `resolve.sh` against another target, set
`inject: {target: <name>}` or `resolve: {target: <name>}`; the top-level
`target:` below always names the broken workload. A `target:` that is not in
`requires` fails `labctl validate`. See
[Targets](../docs/reference/scenario-schema.md#targets-requires-and-target).

### Requiring a scenario

`prerequisites.scenarios` names scenarios that must be active before the
fault can be injected, for a fault that breaks something a scenario set up
(an ArgoCD Application, a Kafka consumer group). `labctl incident inject`
and the API refuse with the `labctl scenario up <name>` to run, and a
`--random` pick leaves the fault out until the scenario is active. labctl
never activates the scenario itself. A name that is not a scenario fails
`labctl validate`. `prerequisites.platform` is for a single component the
fault needs, such as `ingress`, and `--deploy-prereqs` installs it.

### Targeting a workload

`target` names what the fault breaks. The engine exports it to `inject.sh`,
`resolve.sh` and the detection check as `TARGET_NAMESPACE` and `TARGET_WORKLOAD`,
which every script reads instead of hardcoding a name:

```sh
NS="${TARGET_NAMESPACE:-go-api}"
DEPLOY="${TARGET_WORKLOAD:-go-api}"
```

`DOMAIN_SUFFIX` and `MONITORING_NAMESPACE` travel with them, to all three. A
detection check needs the suffix as much as inject and resolve do, the checks
that matter probe the workload through its own ingress, and a script check runs
on the checks runner, which does not inherit the executor's environment.

Both fields are template-resolved. A fault whose target reads
`{{.WorkloadNamespace}}` / `{{.WorkloadName}}` follows whatever app the lab is
bound to, so the same fault can be injected against a built-in app or a user's
own (see [ADR-0014](../docs/adr/0014-workload-binding-and-app-contract.md)). A
fault that pins a literal keeps breaking exactly the workload it names - correct
when the fault only makes sense for that one app.

### Scripts, and the shared library

`inject.sh`, `resolve.sh` and the detection check are executed as files, so the
engine does not template them. They read the target from the environment:

```sh
NS="${TARGET_NAMESPACE:-go-api}"
DEPLOY="${TARGET_WORKLOAD:-go-api}"
```

A fault's own manifests (an alert rule, a NetworkPolicy) are applied by the
script rather than by the engine, so they carry shell-style placeholders and are
rendered through the shared helper before `kubectl` sees them:

```sh
# shellcheck source=/dev/null
. "$(cd "$SCRIPT_DIR/../_lib" && pwd)/render.sh"
render_targeted "$SCRIPT_DIR/manifests/policy.yaml" | kubectl apply -f -
```

An alert rule goes through `render_rule` instead. It renders the same way, and
in a `--silent` inject (`FAULT_SILENT` set) it also renames the PrometheusRule
and its group to `labfault-silent`, because Prometheus' Alerts page shows both
and the fault's name would give the drill away. `resolve.sh` deletes the rule
under both names:

```sh
render_rule "$SCRIPT_DIR/alerts/rule.yaml" | kubectl apply -n "$MON_NS" -f -
kubectl delete prometheusrule "labfault-$FAULT" labfault-silent -n "$MON_NS" --ignore-not-found
```

```yaml
expr: max(kube_pod_container_status_last_terminated_reason{namespace="${TARGET_NAMESPACE}"}) > 0
```

### Running on a cluster with only the app

A fault that needs nothing beyond its workload runs on a cluster that has no
ingress controller and cannot pull the k6 image, such as a small laptop cluster
or one with no network. Two helpers in `_lib` keep a script from assuming either:

- `probe.sh`: `ingress_present` is true when the cluster has an IngressClass,
  which a controller registers when it installs. A detection check probes
  `/health` through the ingress when it is true, and with `service_proxy_get`
  (the API server's service proxy) when it is not.
- `load.sh`: `load_start` sends requests to a Service from the machine running
  `labctl`, through the same proxy, and `load_stop` ends them. `oom-kill` uses
  it when the k6 pod does not reach Running, and its `resolve.sh` stops it. The
  loop also ends by itself after `FAULT_LOAD_SECONDS` (30 minutes).

The API server's proxy does not pass through a workload's NetworkPolicies the
way a pod's traffic does, so on such a cluster `network-blackhole` is graded on
its policy alone.

**A fix outside the app's namespace.** On a [team
server](../docs/reference/cli/server.md#labctl-users-kubeconfig) each participant
has a kubeconfig that can change the apps' namespaces only. When the diagnosis or
the fix of a fault needs another namespace, `inject.sh` calls
`grant_participants <namespace>` from `incidents/_lib/participants.sh` once the
namespace exists. If the namespace outlives the fault, `resolve.sh` calls
`revoke_participants <namespace>`. Both do nothing in a lab with no participants.

Directories under `incidents/` beginning with `_` are not faults - `_lib` holds
these shared helpers.

**Calibrate against the binding, not a fixed app.** A fault that hardcodes an
absolute number is wrong for the next application. `oom-kill` samples the
workload's recent working set, starts with a limit above that reading, and
tightens it until traffic produces an OOMKill. When metrics are unavailable it
falls back to the workload's request or a small-service default.

`references` and `snippets` use the same shape as scenarios (see
[scenario schema → References and snippets](../docs/reference/scenario-schema.md#references-and-snippets)):
a reference is `{label, url, note?}`; a snippet is `{label, description?, yaml |
path, exercise?, apply?}` with exactly one of `yaml`/`path` (a `path` is relative
to the incident directory). Both are template-resolved for the app the fault is
injected into and shown by `labctl incident info <name>`, with long comment
blocks trimmed from the body. `labctl validate` fails on a dangling snippet `path`.

### Paging (`expectAlert`, on-call drills)

A fault that sets `expectAlert` must ship `alerts/rule.yaml`, a
PrometheusRule labeled `release: prometheus` (so kube-prometheus-stack
loads it) whose alert carries `labfault: "true"` (so Alertmanager routes it
to the pager, see `platform/monitoring/metrics/prometheus/values.yaml`).
`inject.sh` arms the rule (tolerating a missing monitoring stack),
`resolve.sh` disarms it, and `labctl incident status` reports whether the
page fired by querying the Alertmanager API
(`ALERTMANAGER_URL`, default `http://alertmanager.<DOMAIN_SUFFIX>`).
On a lean lab (`labctl init --lean`) there is no monitoring stack: the fault
and its verify work as usual, but no alert fires. Add metrics with
`labctl platform up monitoring/metrics/prometheus` to get the page.
Pages land in the in-cluster **pager** (`labctl service up pager`) unless
`ALERT_WEBHOOK_URL` points Alertmanager somewhere else.

## Rules for fault authors

1. **Target only the demo apps** (`go-api`, `echo-server`) or a dedicated
   fault namespace, never platform components or `kube-system`.
2. **Record what you change, away from what you break.** Save the original
   values with `fault_state_save` from `incidents/_lib/state.sh`; `resolve.sh`
   reads them with `fault_state_get` and ends with `fault_state_clear`.
   The record is a ConfigMap `labfault-<name>` in `kube-system`. Never annotate
   or label the object the fault breaks: the original value would be on screen
   in the learner's first `kubectl describe`. A check that passes a lab with no
   record asks `fault_recorded` first, which tells "no record" from "the
   cluster did not answer".
   `resolve.sh` also calls `clear_marks "$NS" "$DEPLOY"` from
   `incidents/_lib/marks.sh`, which removes every `labfault-*` annotation from
   the Deployment and its ReplicaSets, not only the fault's own: `kubectl
   rollout undo` copies an old ReplicaSet's annotations back onto the
   Deployment. Other annotations are left alone.
3. **`resolve.sh` must never fail the user.** It runs after any amount of
   manual fixing; every step tolerates "already fixed" (`--ignore-not-found`,
   guards, `|| true` where safe).
4. **Portable shell** (CONTRIBUTING.md golden rules 1) - these scripts are
   shellcheck'd and portability-linted in CI.
5. **Write the detection check as "what must be true when healthy"**: it
   doubles as the resolution detector and the challenge grader.
6. Hints go from gentle nudge to near-answer; the last hint may name the
   resource, the solution names the command.
7. **Nothing `inject.sh` prints names the fault**, and nothing it writes on the
   learner's objects does either. An object the fault adds to the workload's
   namespace takes the name it would have in a real cluster
   (`default-deny-ingress`, not `labfault-…`) and no `labfault` label;
   `resolve.sh` finds it again through the fault's record.
8. **`inject.sh` finishes inside the `incident.inject` run timeout (5
   minutes)**, counting every rollout and wait on the wall clock. A fault that
   waits for its symptom and does not see it in time runs its own `resolve.sh`
   and exits non-zero, so a failed inject never leaves the lab half changed.
   With several waits, take each one's timeout from `time_left` in
   `incidents/_lib/workload.sh`: they then share one budget, which leaves room
   for the undo.

## Testing a fault

The tests run the real scripts against a scripted `kubectl` (`stub_script` in
`src/test/shell/helpers/stub.bash`), so they need no cluster.

**The detection check** gets one test per lab state in `incident_checks.bats`:

| State | The check must |
|---|---|
| Solved | pass |
| The fault is in | fail, with a message that says what is wrong |
| Each wrong fix that hides the symptom (scaled to zero, the symptom relabelled away) | fail |
| The workload or a tool is missing | fail with a reason, never pass and never exit silently |

**`inject.sh` and `resolve.sh`** join the tables at the top of
`incident_faults.bats`, which assert for every fault that inject makes its
change, fails when that change fails, records before it changes anything,
carries on without the alert rule, and gives nothing away in its output or on
the workload's objects. Add tests of the fault's own for: a second inject
changes nothing; resolve restores each recorded case; resolve after a hand fix
leaves the learner's fix alone; resolve with no record still recovers or says
how.

Run them with `bats src/test/shell/incident_checks.bats
src/test/shell/incident_faults.bats`. They are the hermetic half; the
[incident review](../docs/authoring/incident-review.md) on a live lab is the
other.

**`test/solve.sh`** is the hand fix from `solution.md` as a script, run by the
nightly cluster suite after a real inject; the detection check must then pass
([TESTING](../docs/TESTING.md#real-cluster)). It uses `kubectl` the way a
learner would, never `resolve.sh`. Try it on your own lab with
`make test-cluster ITEM=incident/<name>`.

## Reviewing a fault

`labctl validate` proves a fault is well-formed and `resolve` proves it is
reversible. Neither proves it is a good drill. The
[incident review](../docs/authoring/incident-review.md) workflow does: it
injects the fault on a live lab, diagnoses it blind, walks the hint ladder,
false-fix tests the detection check in both directions, exercises the escape
hatch from every state a learner can leave behind, and scores the result out of
5. Below 4.8, the fault is still a draft.

## Current faults

| Fault | Category | Severity | Level | Time | What breaks |
|-------|----------|----------|-------|------|-------------|
| `crashloop-bad-config` | workload | high | beginner | 15m | a config change sets the workload's `PORT` to a port that cannot exist and no old pod is left serving - every pod crash-loops with the error in its logs, and every request fails |
| `bad-deploy-rollout` | workload | medium | beginner | 10m | the workload is "deployed" with a tag that was never pushed - rollout sticks in ImagePullBackOff |
| `oom-kill` | resources | high | beginner | 10m | the workload's memory limit is cut just below what it needs under load, and k6 traffic is started (or requests are sent through the API server when the k6 pod cannot run) - the pod idles fine and is OOMKilled once requests arrive |
| `network-blackhole` | network | high | intermediate | 20m | a deny-all-ingress NetworkPolicy lands in the workload's namespace - the service goes dark for every caller, the ingress included |
| `service-selector-broken` | config | medium | beginner | 10m | the workload's Service selector stops matching its pods - endpoints empty, pods perfectly healthy (sneaky) |
| `stray-pod-behind-service` | network | high | advanced | 25m | a hand-run, Ready pod copies the Service labels but calls a dead upstream - endpoints have one extra address and a steady fraction of requests burn the SLO |
| `noisy-neighbor` | resources | low | intermediate | 15m | a batch tenant lands on the workload's node with big CPU requests and no limits, and takes the machine |
| `pending-unschedulable` | resources | medium | intermediate | 15m | a launch scales the workload to 4 and raises its CPU request past any node's allocatable CPU, so the new replicas stay Pending (`Insufficient cpu`) while the old ones serve; nothing crashes |
| `liveness-probe-kill` | workload | high | intermediate | 20m | a values update points the liveness probe at `/healthz`, a path the app does not serve; the kubelet kills a healthy app every 40 seconds or so (exit 0, `Liveness probe failed: ... statuscode: 404`) and k6 traffic sees bursts of 5xx |
| `probe-misconfigured` | workload | high | intermediate | 20m | a refactor points the readiness probe at `/healthz`, a path the app does not serve; pods stay Running but never Ready, so the Service has no endpoints and every request fails - unlike `liveness-probe-kill`, nothing restarts and no logs show an error |
| `missing-secret-key` | config | high | intermediate | 15m | a credential rotation renames the key the workload reads from its Secret, then a node rotation replaces the pods; none can start (`CreateContainerConfigError`, `couldn't find key ... in Secret`), a full outage with no logs |
| `cpu-throttling` | resources | medium | advanced | 25m | the CPU limit is cut to a third of what the workload uses under the steady k6 load it starts; no restarts, no errors, every pod Ready, but `kubectl top` pins at the limit, throttling climbs and p99 latency goes to seconds |
| `hpa-not-scaling` | resources | medium | intermediate | 20m | a release removes the container's CPU request and limit while the app runs under steady k6 load with a CPU autoscaler; the HorizontalPodAutoscaler shows `<unknown>` for its target (`missing request for cpu`) and the replica count never moves, while every pod is Ready. inject sets the target from the CPU it measures under that load. Scaling by hand, raising `minReplicas`, deleting the autoscaler and a CPU request too large for that load fail the check, which asks for an autoscaler that reads CPU and has scaled the app. It needs a metrics API, which k3d has and kind does not. It pages `LabFaultAutoscalerInactive` |
| `dns-egress-blocked` | network | high | advanced | 25m | a default-deny egress policy added for security allows the upstream's port but not DNS; inbound traffic and `/health` work, every pod is Ready, and requests that call the upstream fail with a failed lookup. Unlike `network-blackhole`, the requests arrive |
| `webhook-cert-expired` | config | high | intermediate | 20m | a validating webhook that checks every new pod in the workload's namespace, with `failurePolicy: Fail`, serves a certificate that expired yesterday; the next release creates a ReplicaSet the API server refuses pods to (`FailedCreate`, `x509: certificate has expired`), so the old pod keeps serving and the rollout never moves. Deleting the webhook or setting it to `Ignore` lets pods in and drops the rule it enforces |
| `tls-cert-renewal-failed` | network | high | intermediate | 20m | the workload's ingress serves its host over TLS from a Secret that holds a certificate which expired yesterday, and its cert-manager Certificate is pointed at a ClusterIssuer whose CA Secret does not exist, so renewal never completes; clients get `certificate has expired` while every pod is Ready. Pasting a self-signed certificate, giving the broken issuer a new CA of its own, or removing `tls` from the ingress hides the error and is refused; resolve returns the ingress to plain HTTP and removes everything the fault made, fixed or not, so the drill runs again. It pages `LabFaultCertificateNotReady` from cert-manager's `certmanager_certificate_ready_status` metric |
| `rbac-forbidden-serviceaccount` | config | high | intermediate | 20m | a small `pod-reporter` in the `ops` namespace lists the app's pods and services; its RoleBinding is changed to name the `default` ServiceAccount instead of `pod-reporter`, so the reporter is refused (`Forbidden`) and crash-loops while the app is untouched. Binding `cluster-admin`, granting wildcards, granting the reads in every namespace or granting `default` stops the errors and fails the check, which asks for least privilege |
| `envoy-upstream-reset` | network | high | intermediate | 20m | the mesh scenario's canary Service declares a protocol its app does not speak on its HTTP port; the sidecars use it, so every call from the meshed load client fails with a 502 from the proxy (`upstream connect error or disconnect/reset before headers`) while every pod is Ready and the app logs nothing. Requires `mesh-traffic-management`. Removing the pods from the mesh makes requests work and fails the check, which asks for the sidecar to stay. It pages `LabFaultMeshRequestsFailing` from `istio_requests_total` |
| `helm-release-stuck` | config | medium | intermediate | 15m | a deploy of the workload was cancelled after Helm recorded the upgrade, so the release sits in `pending-upgrade`; the app keeps serving its old version, and every new deploy fails with `another operation (install/upgrade/rollback) is in progress`. Rolling back, or removing only the pending revision, fixes it; uninstalling and reinstalling loses the release history and fails the check |
| `exec-format-error` | workload | medium | intermediate | 20m | a new go-api release is built for the other CPU architecture than the nodes and rolled out; the new pod crash-loops (`exec format error`) while the old ReplicaSet keeps serving, so the release never finishes and the crash-loop alert fires. It builds the app from `apps/go-api` and loads the image into k3d or kind; resolve sets the recorded image back |
| `liveness-checks-dependency` | workload | high | intermediate | 20m | a Postgres maintenance window (a NetworkPolicy on the Postgres pods that admits every namespace but the workload's) makes the database unreachable while the app's `/health` pings it (`HEALTH_CHECK_DATABASE=true`) and the liveness probe asks `/health`; every pod fails the probe and restarts about once a minute, so the whole app is down although `/version` and the other pages that never use the database work. It puts the app on the lab's Postgres first and needs an image with the `health-database` feature. The window is not the fault: removing the policy, deleting the probe, restarting the pods, slowing the probe down and removing `DATABASE_URL` fail the check; a liveness probe on a path that does not use the database, or the database check switched off, passes. It pages `LabFaultPodRestarting` |
| `postgres-too-many-clients` | resources | high | intermediate | 20m | go-api runs on the lab's Postgres, where its database role has a connection quota (`CONNECTION LIMIT`). A change raises the pool size so that replicas times pool is above the quota. The pod that starts first holds every connection the role may open, the next one gets `FATAL: too many connections for role "app"` (SQLSTATE 53300) and answers 500 on `/`, and every pod stays Ready because `/ready` never queries the database. Scaling to one pod, raising or removing the quota, removing the database or a restart fails the check; a pool that fits the quota passes. It pages `LabFaultErrorRate` |
| `stale-upstream-ip` | network | high | intermediate | 20m | the app calls an `inventory` upstream by name; the name is served by a headless Service, so it resolves to the pod's IP, and the app resolves it once at start. The upstream is redeployed and its pod takes a new IP, so every request fails with a 502 (connection refused or a timeout) while the name resolves correctly, the upstream is healthy from any other pod and the app stays Ready. Restarting the app works until the next redeploy and fails the check, as does removing the upstream call or pointing it at an IP or another Service; making the app resolve on every request, or calling a Service with a stable IP, passes. It pages `LabFaultErrorRate` |
| `configmap-mount-shadows-dir` | config | medium | beginner | 15m | a settings ConfigMap is mounted at `/app`, the directory the image keeps its program in, so the mount replaces the directory; the new pod cannot find `./app` (`StartError`, then `CrashLoopBackOff`) while the old ReplicaSet keeps serving, so the rollout never finishes and the container alert fires. Deleting the mount, deleting the ConfigMap or scaling to zero hides the error and fails the check; mounting only the file with `subPath`, or the ConfigMap at a directory of its own, passes. Resolve removes the volume, the mounts and the ConfigMap |
| `dns-search-list-overridden` | network | high | intermediate | 20m | go-api calls its upstream by the short name `echo-server.echo-server`; the Deployment is given `dnsPolicy: None` with the cluster DNS server and a search list of only `cluster.local`, so the short name has no candidate that exists and every call to the upstream fails with `no such host`. CoreDNS is healthy, the full name resolves, `/health` works and every pod is Ready. Restarting the pods or removing `UPSTREAM_URL` fails the check; the cluster's own resolver settings, a search list with `svc.cluster.local` or the full upstream name pass. It pages `LabFaultErrorRate` |
| `pvc-pending` | storage | medium | beginner | 15m | a release adds a PersistentVolumeClaim, `<app>-uploads`, that names a StorageClass from another cluster (`gp3`); no volume is ever made, the claim and the new pod stay Pending (`unbound immediate PersistentVolumeClaims`) and the old pod keeps serving. Rolling back or an `emptyDir` fails the check |
| `volume-permission-denied` | storage | high | intermediate | 20m | a release adds a container, `archiver`, that writes to a claim as user 10001, after a restore that ran as root left the volume `root:root` with mode 755; the pod has no `fsGroup`, so every write fails (`Permission denied`), the container is Running and never Ready, and the `Recreate` rollout has already taken the old pod away. A pod-level `fsGroup` and an init container that sets the owner pass. Running as root, a privileged container, an `emptyDir`, a new empty claim and a rollback fail the check, which writes a file through the running container. The claim asks for a `local` volume, because the kubelet ignores `fsGroup` on the `hostPath` ones kind makes by default. It pages `LabFaultNoReplicasAvailable` |
| `config-change-not-live` | config | high | beginner | 15m | the app reads its upstream's address from a ConfigMap through an environment variable; the upstream moves to a new Service, the ConfigMap is updated and nothing restarts the pods, so they go on calling the old address and every request that needs it fails with a 502. Typing the address into the Deployment fails the check |
| `namespace-stuck-terminating` | config | medium | intermediate | 20m | the namespace `preview-142` was deleted while it held a custom resource with a finalizer, and the operator that clears the finalizer is gone; the namespace stays Terminating and `kubectl get all` shows nothing. The check wants the cleanup the finalizer stood for as well, and fails a namespace forced away through `/finalize` |
| `node-taint-not-tolerated` | resources | medium | intermediate | 15m | a node is labelled and tainted for the app, and the release that moves the app there tolerates the right key and value for the wrong effect (`NoExecute`, not `NoSchedule`); the new pod is Pending (`untolerated taint`). Removing the taint fails the check |

`dns-blackhole` and `pvc-full` were considered and dropped: DNS exec probes and
how a volume fills up vary too much with the local storage and CNI setup for
detection to be reliable on a default k3d cluster. `network-blackhole`,
`service-selector-broken` and `pvc-pending`, which never gets as far as a
volume, cover the same ground dependably.

## Using faults

```bash
labctl incident list
labctl incident inject service-selector-broken     # or --random [--seed N] [--silent]
labctl incident status                             # runs the detection check
labctl incident hint                               # next hint (recorded)
labctl incident resolve                            # escape hatch
```
