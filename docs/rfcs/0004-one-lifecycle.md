# RFC 0004: One lifecycle: start, reset, teardown

**Status:** Accepted; implemented in labctl
**Author:** @sagar2395
**Date:** 2026-12-20

## Summary

Each job in the lab gets one command. `labctl start` builds the lab, `labctl
reset` clears it and keeps the cluster, `labctl reset --rebuild` deletes the
cluster and builds it again, `labctl teardown` deletes it, and `labctl doctor`
checks it. The older commands that did the same jobs under other names stay for
one release, are hidden from `labctl --help`, and print the command to use.

## Motivation

A newcomer who wants a lab meets five commands that build a cluster: `start`,
`init`, `lab up`, `runtime up` and `reset`. Several others remove one: `teardown`,
`lab down`, `runtime down` and `reset`. `lab reset` and `reset` sound the same
and are not:

- `labctl reset` was `teardown` followed by `init`. It deleted the cluster and
  took several minutes, with no question first.
- `labctl lab reset` kept the cluster and removed scenarios, apps and platform
  components, after asking.

`init` and `start` also overlap. `init` builds the full lab with no incident, so
a first-time user who picks `init` gets metrics and Grafana they did not ask
for, and a lab that is heavier than the one `start` builds. `check` and `doctor`
both probe the environment, with different output and different exit rules.

The cost is a first screen that lists thirty commands in four groups, and a
learner who has to know the history of the tool to choose between them.

## Design

### The commands

| You want to | Command |
|---|---|
| Build the lab and get a first incident | `labctl start` |
| Build the lab with metrics and Grafana | `labctl start --full` |
| Clear the lab and keep the cluster | `labctl reset` |
| Delete the cluster and build it again | `labctl reset --rebuild` |
| Delete the cluster | `labctl teardown` |
| Check the machine, the cluster and the ingress | `labctl doctor` |
| List recent results | `labctl results` |

### `reset` keeps the cluster

`labctl reset` returns the lab to what `labctl start` builds: the cluster, the
ingress and the app `start` deploys. It undoes the active incident, aborts an
active challenge, deactivates scenarios, stops traffic, and removes every other
app and platform component. It prints what it keeps and what it removes, then
asks you to type `yes`. `--yes` skips the question. Without a terminal and
without `--yes` there is no answer, so it prints `Aborted.` and changes nothing.

`labctl reset --rebuild` is what `reset` did before: delete the cluster and
build it again. A lab that had metrics and Grafana gets them back; a lean lab
stays lean.

Because `reset` changes meaning, the first run without `--rebuild` prints one
line on stderr:

```text
reset now keeps your cluster; to delete and rebuild it: labctl reset --rebuild
```

The line is shown once per lab, then never again.

### `start --full`

`labctl start --full` does what `labctl init` did without `--lean`: the cluster,
the ingress, metrics and Grafana. On a lean lab that is already running it adds
what is missing. Then it deploys the app and starts the incident, as `start`
does.

### `results`

`labctl results` with no subcommand lists the 20 latest results, newest first:
incidents, challenges, scenario checks and learning modules, the same records
`labctl results export` writes. `--all` lists every one. `incident history` and
`challenge history` stay.

### `doctor` and the old checks

`labctl doctor` already checked the tools and Docker. When the lab has a
cluster it now also says whether the cluster answers and whether the ingress
controller runs. A cluster that is not running is a note with `labctl start`,
not a problem, so `doctor` still passes on a machine that has not built a lab
yet. A missing tool is a problem, and `doctor` ends by naming `labctl
setup-tools`.

### Old to new

| Old command | Use instead | What the old command does now |
|---|---|---|
| `labctl init` | `labctl start --full` | runs as before, prints the new command |
| `labctl init --lean` | `labctl start` | runs as before, prints the new command |
| `labctl lab up`, `labctl runtime up` | `labctl start` | runs as before, prints the new command |
| `labctl lab down`, `labctl runtime down` | `labctl teardown` | runs as before, prints the new command |
| `labctl lab reset` | `labctl reset` | runs as before (it also removes the app `reset` keeps), prints the new command |
| `labctl check tools\|cluster\|ingress` | `labctl doctor` | runs as before, prints the new command |
| `labctl reset` (the old meaning) | `labctl reset --rebuild` | changed: it now keeps the cluster, and says so once |

Each notice is one line on stderr, such as `labctl lab up is now: labctl
start`, so a script that reads stdout sees no change. `labctl lab snapshot`,
`snapshots`, `restore`, `delete`, `status` and `labctl runtime status` do not
move and stay in the help. `lab delete` removes a snapshot, not a cluster, so
it has no replacement.

### The first screen

`labctl --help` lists the commands in five groups: Start here, Your lab, Game
days, Advanced and Author. The hidden commands above are not in it. Every
command's one-line description says what it does in plain words, `--project-dir`
is out of the help, and `--app` is listed only under the commands where it
changes what runs.

## Alternatives considered

- **Keep `init` visible next to `start`.** It leaves two ways to build the
  lab, and the reason to choose between them is a detail about Grafana. A flag
  on `start` says the same thing in one place.
- **Make `reset` ask whether to rebuild.** A prompt that changes what a command
  destroys is easy to answer without reading. Two spellings are harder to
  confuse.
- **Rename the old commands and keep no aliases.** Scripts and CI jobs call
  `labctl init` and `labctl runtime up` today. A release with a notice gives
  them time to move.

## Impact on existing content and compatibility

- Scripts and workflows that call the old commands keep working for one
  release and print the notice on stderr. Exit codes and stdout are unchanged,
  except for `labctl reset` itself, which now keeps the cluster. A script that
  relied on `reset` deleting the cluster must call `labctl reset --rebuild`.
- The hidden commands are removed in the release after the one that ships this
  RFC. Their tests are removed with them.
- `labctl challenge start` takes `--yes` and `--deploy-prereqs` stays as an old
  name for it, hidden from the help, as `scenario up` does.
- The web UI and the docs name the new commands. The REST API is unchanged:
  `POST /api/v2/lab/reset` keeps its meaning.
