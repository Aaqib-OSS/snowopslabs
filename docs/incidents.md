# Incident library

Incidents are reversible production failures that labctl injects into your lab
while traffic flows. Each one starts the way a page does: with a symptom, not
a cause. You diagnose it with the usual tools (`kubectl`, Grafana, logs and
traces), fix it the way you would in production, and its detection check
tells you whether the fix holds. Time to resolve and hints used are recorded.

- **Running one?** The commands and flags are in the
  [CLI reference](reference/cli/incidents.md).
- **Writing one?** The file contract and the rules for incident authors are in
  [incidents/README.md](../incidents/README.md).

## Run an incident

```bash
labctl incident list                                         # every incident, by category and severity
labctl incident inject crashloop-bad-config --deploy-prereqs # break the lab
labctl incident status                                       # resolved yet?
labctl incident hint                                         # the next hint, one at a time
labctl incident resolve                                      # the escape hatch: put the lab back
```

For a game day, inject an incident without naming it:

```bash
labctl incident inject --random --silent                           # a surprise incident, name hidden
labctl incident inject --random --seed 42                          # the same pick for everyone on the team
labctl incident inject --random --not-since 1h                     # skip incidents from the last hour
labctl incident inject --random --exclude oom-kill,cpu-throttling  # skip named incidents
labctl incident inject --random --from oom-kill,cpu-throttling     # pick only from these incidents
```

[Running a game day](game-day.md) covers a whole team session on one shared
lab: roles, the day before, rounds, rescuing a round and the review.

## The incidents

What you see when you start. The cause is what you have to find, so it is not
listed here; `labctl incident solution <name>` has the full walkthrough when
you want it.

### Workload

| Incident | Severity | What you walk into |
|---|---|---|
| `crashloop-bad-config` | high | The app went down minutes after a config change. Every pod starts, dies within a second and starts again, and no old pod is left to serve. |
| `bad-deploy-rollout` | medium | A release is stuck. New pods never start while the old version keeps serving. |
| `liveness-probe-kill` | high | The app restarts every 40 seconds or so and users get bursts of errors. Every restart looks clean, with no crash and no OOM kill. |
| `probe-misconfigured` | high | Every request fails after a rollout, though every pod is Running with zero restarts. READY never reaches 1/1, and the Service has no endpoints. |
| `liveness-checks-dependency` | high | During an announced database maintenance window the whole app is down, not only the pages that need the database. Every pod restarts about once a minute and the Service has no endpoints for long stretches, yet `/version` and the other database-free pages work on a pod you ask directly. |
| `exec-format-error` | medium | A new release never finishes rolling out. The new pod crash-loops while the old one keeps serving, so users see nothing wrong and the crash-loop alert is the only page. |

### Network

| Incident | Severity | What you walk into |
|---|---|---|
| `network-blackhole` | high | Requests from other pods, and through the ingress where there is one, fail or time out, yet the pods are Running and Ready, the logs are quiet and nothing was deployed. |
| `stray-pod-behind-service` | high | A steady fraction of requests fails, not all of them. Every pod is Ready and the app's own error panel is flat. |
| `dns-egress-blocked` | high | After a security hardening, most requests fail with 502. `/health` answers, every pod is Ready, and the dependency the app calls is healthy from anywhere else. |
| `tls-cert-renewal-failed` | high | Users get certificate errors on the app's HTTPS host: the certificate has expired. Every pod is Ready, the app answers, and cert-manager was supposed to renew it. |
| `envoy-upstream-reset` | high | Calls to the canary Service from the meshed load client fail with a 502 from the proxy (`upstream connect error or disconnect/reset before headers`). Every pod is Ready, nothing restarted and the app logs no errors. Needs the `mesh-traffic-management` scenario. |
| `stale-upstream-ip` | high | Since the upstream team redeployed, every request that needs their service fails with a 502, connection refused or a timeout. The name resolves to the new pod and the service answers from any other pod, and the app is Ready and has not restarted. |
| `dns-search-list-overridden` | high | Every request that calls the upstream fails with 502 and the error says the upstream's host was not found. `/health` answers, every pod is Ready, and the upstream and cluster DNS are fine for other pods. |

### Resources

| Incident | Severity | What you walk into |
|---|---|---|
| `oom-kill` | high | The app came up clean, served for a minute, then the restart count started climbing. Nothing was deployed. |
| `cpu-throttling` | medium | p99 latency is in seconds while the median looks fine. No restarts, no errors, and the node is nearly idle. |
| `hpa-not-scaling` | medium | Traffic has gone up and the app still runs the pods it started with. Its autoscaler has the right target and limits, every pod is Ready and the nodes have room. |
| `pending-unschedulable` | medium | The app was scaled to 4 for a launch and READY has said 3/4 ever since, on mostly idle nodes. |
| `node-taint-not-tolerated` | medium | A node was reserved for the app and today's release moves it there. The new pod is Pending while the reserved node has plenty of room. |
| `noisy-neighbor` | low | The node the app runs on is out of CPU. Nothing you deployed changed, and the other nodes are idle. |
| `postgres-too-many-clients` | high | go-api moved onto the lab's Postgres last week and has been healthy. After this morning's change a share of requests fail with a 500, some pods serve and others do not, and every pod is Ready. |

### Storage

| Incident | Severity | What you walk into |
|---|---|---|
| `pvc-pending` | medium | A release that adds a disk works in the cloud test cluster and never starts here. The new pod has no node, no logs and no restarts, and the nodes have plenty of room. |
| `volume-permission-denied` | high | A release that keeps an archive on a disk replaced the old pod and never became Ready, so nothing serves. The disk is attached and every container is Running with no restarts. |

### Config

| Incident | Severity | What you walk into |
|---|---|---|
| `service-selector-broken` | medium | The Service has no ready endpoints and every request to it is a 503, but every pod is Running and Ready. |
| `missing-secret-key` | high | After a credential rotation and a node rotation, no pod has started. There are no logs and no restarts. |
| `helm-release-stuck` | medium | Every deploy fails with `another operation (install/upgrade/rollback) is in progress`. The app still serves the version it had, and every pod is Ready. |
| `webhook-cert-expired` | high | A routine release is stuck. The old pod keeps serving, but no new pod ever appears: nothing to describe, no logs to read. |
| `configmap-mount-shadows-dir` | medium | A change that added a settings file never went live. The new pod will not run and restarts, the old one keeps serving, and the pod's events say a file the image should have is not there. |
| `rbac-forbidden-serviceaccount` | high | The pod-reporter in the `ops` namespace, which reports on the app's pods, started failing and restarting. Nothing in its image changed and the app itself was not touched. |
| `config-change-not-live` | high | The pricing team moved their service and the app's settings were updated to match, but every request that needs a price still fails with a 502. The app is Ready, and nobody has released it today. |
| `namespace-stuck-terminating` | medium | A preview environment was deleted and never went away. Its namespace has been Terminating ever since, it looks empty, and nothing can create it again. |

## Challenges built on them

A [challenge](../challenges/README.md) injects one or more of these incidents,
starts a clock and grades your fix. The score starts at 100, loses points for
hints and for time over par, and scales with the checks you pass.

| Challenge | Par time | What it sets up |
|---|---|---|
| `restore-broken-deploy` | 6m | `bad-deploy-rollout` |
| `make-the-slo-green` | 6m | `stray-pod-behind-service` |
| `find-the-memory-leak` | 8m | `oom-kill` |
| `on-call-shift` | 12m | Two incidents at once, unnamed: `missing-secret-key` and `liveness-probe-kill` |

```bash
labctl challenge list
labctl challenge start restore-broken-deploy
labctl challenge submit
```

Two [learning paths](../learn/README.md) use them. `kubernetes-foundations`
ends with an incident you diagnose and fix by hand, after building the lab,
deploying an app and turning on observability. `kubernetes-on-call` takes nine
of them in order, beginner first, then the `on-call-shift` challenge:
`labctl path start kubernetes-on-call`.
