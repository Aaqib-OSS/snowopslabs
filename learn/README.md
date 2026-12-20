# Learning Paths

Learning paths are guided, ordered tracks that walk you through real lab
exercises (cluster setup, app deployment, observability, and incident
response) with machine-verifiable completion checks at every step.

## Shipped paths

| Path | Modules | Level | Time | What it covers |
|------|---------|-------|------|----------------|
| `kubernetes-foundations` | 4 | beginner | 45m | Cluster up, deploy an app with Helm, enable observability, then diagnose and hand-fix a real incident |
| `kubernetes-on-call` | 10 | beginner to advanced | 155m | Nine incidents that page an on-call engineer most, beginner first, then the timed `on-call-shift` challenge. Each step passes when you fixed it yourself |

`kubernetes-foundations` is written for someone starting from no cluster. On a
lab that is already running, its first two modules pass immediately - that is
expected, and the path says so. `kubernetes-on-call` is the next step after
your first fix: `labctl learn start kubernetes-on-call`.

## Directory layout

```
learn/
  <path-name>/
    path.yaml          # path metadata + ordered module list
    intros/            # per-module markdown intro files (optional)
    checks/            # per-module shell scripts for completion checks (optional)
```

## path.yaml schema

```yaml
name: kubernetes-foundations     # must match directory name
displayName: "Kubernetes Foundations"
description: "A short description shown in `labctl learn list`."
tags: [kubernetes, observability]
track: kubernetes                # kubernetes | cicd | iac; default kubernetes
level: beginner                  # beginner | intermediate | advanced; default intermediate
minutes: 45                      # informational; estimatedMinutes is accepted as an alias

modules:
  - name: init-cluster           # unique within the path
    displayName: "Start the cluster"
    why: "Get a cluster to practise on."   # optional; one plain sentence on what the step teaches
    intro: intros/01-init-cluster.md   # optional; relative path
    action:
      type: command              # command | scenario | incident | challenge
      ref: "labctl start"   # what the learner must do
    check:
      name: cluster-reachable
      type: script               # http | script | promql
      script: checks/cluster-reachable.sh
      timeoutSeconds: 30
```

### action.type values

| type | ref means |
|------|-----------|
| `command` | A shell command for the learner to run (shown verbatim) |
| `scenario` | A scenario name; the learner runs `labctl scenario up <ref>` |
| `incident` | An incident name; the learner runs `labctl incident inject <ref>` and resolves it |
| `challenge` | A challenge name; the learner runs `labctl challenge start <ref>`. `labctl validate` fails when the challenge does not exist |

### check.type values

| type | fields |
|------|--------|
| `http` | `url`, `expectStatus` - HTTP GET must return the given status (`expectedStatus` is a deprecated alias) |
| `script` | `script`: bash script relative to the path dir; exit 0 = pass |
| `promql` | `query`, `operator`, `value` - queries Prometheus and compares the result |

A check of any other type, or one missing the fields its type needs, fails
`labctl validate`: the path runner could not grade it, so the module could
never be completed.

## Authoring a new path

1. Create `learn/<your-path-name>/path.yaml`.
2. Add intro markdown files in `intros/` (optional but recommended).
3. Add completion-check scripts in `checks/` (for `type: script` checks).
4. Run `labctl learn list` - if the path appears, the schema is valid.

The schema is validated by `go test ./internal/learn/...` in CI - a broken
`path.yaml` fails the build before it reaches the cluster.

## Reviewing a path

`labctl validate` proves a path is well-formed and its refs resolve. It does not
prove the path teaches. The
[learning review](../docs/authoring/learning-review.md) workflow does: it walks
the path cold on a live lab, runs every module's check *before* the module's
work to catch checks that are already green, times the walk against
`minutes`, and scores the result out of 5. Below 4.8, the path is still
a draft.

## Rules for path authors

1. Checks must be idempotent and exit 0 only when the module's objective is
   truly complete (not just "the lab is up").
2. Intro files must live inside the path directory, no `..` or absolute paths.
3. Action refs must name real scenarios or incidents (names validated at load time
   by the scenario/incident engines when the module is run).
4. Keep paths self-contained: do not depend on external URLs or credentials
   that won't be present on every lab machine.
