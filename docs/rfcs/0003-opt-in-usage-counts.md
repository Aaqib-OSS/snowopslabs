# RFC 0003: Opt-in anonymous usage counts

**Status:** Accepted; implemented in labctl, receiver in tools/usage-receiver
**Author:** @sagar2395
**Date:** 2026-12-16

## Summary

Add usage counts to `labctl` that are off unless you turn them on. When on,
`labctl` sends a few counts after things that already count as a success: the
first `labctl init` that finishes, a fault you resolve, a learning module or
challenge you pass. Each count carries the `labctl` version, the OS, the
architecture and the runtime profile, and nothing that names you, your cluster
or your files. `labctl usage show` prints exactly what would be sent. Offline,
or with the receiver down, the lab behaves the same and shows nothing.

This RFC settles the design only. No code lands until it is accepted
([#175](https://github.com/snowops-oss/snowopslabs/issues/175)).

## Motivation

Today `labctl` makes no network calls of its own: every HTTP request it sends
goes to the local cluster (Grafana, the ingress, alert and check endpoints).
That is a property worth keeping by default.

It also means maintainers only see who arrives. Release downloads and clones
say how many people fetched the lab. They do not say how many got a cluster up,
how many resolved a fault, or where people stop. Issues come from the few who
get far enough to file one and know how. So first-run work is prioritised by
guesswork: we cannot tell whether `labctl init` failing on one runtime profile
is rare or the main reason people leave, or whether anyone gets past the first
incident.

Users pay for that guess. Fixes go to whatever was reported loudest, not to
the step where most people get stuck.

## Design

### Consent

- **Off by default.** A fresh install sends nothing. Declining, ignoring the
  question, or never being asked all leave it off.
- **Asked once, and only in a terminal.** After the first `labctl init` or
  `labctl start` that succeeds on a machine, `labctl` asks:

  ```text
  Send anonymous usage counts to the SnowOps Labs maintainers? They show
  which first steps work and where people get stuck. See what is sent with
  `labctl usage show`. [y/N]
  ```

  Only `y` or `yes` turns it on. Enter, anything else, or end of input means
  no. The answer is saved, so the question never comes back on that machine.
- **Never asked** when stdin or stdout is not a terminal, when `CI` is set,
  or when `DO_NOT_TRACK=1` is set. In those cases it stays off and nothing is saved, so a later run in a
  terminal can still ask.
- **Changed at any time:**

  ```bash
  labctl usage on      # start sending
  labctl usage off     # stop, and delete anything not yet sent
  labctl usage status  # on or off, and where the setting lives
  labctl usage show    # the exact JSON that would be sent, sending nothing
  ```

- **Overrides win over the saved setting:** `SNOWOPS_USAGE=off` or
  `DO_NOT_TRACK=1` turns it off for that process, whatever was saved.

The setting lives in `$SNOWOPS_HOME/usage.json` (`~/.snowops/usage.json` by
default), next to labctl's other state:

```json
{ "enabled": false, "asked": true }
```

### Payload

One JSON object per event. These are all the fields; the reference page lists
them again and `labctl usage show` prints them for real:

| Field | Example | Meaning |
|---|---|---|
| `event` | `init_succeeded` | One of the events below |
| `first` | `true` | The first time this event happened on this machine |
| `version` | `1.13.0` | `labctl` version |
| `os` | `linux` | `runtime.GOOS` |
| `arch` | `arm64` | `runtime.GOARCH` |
| `profile` | `k3d` | `PROFILE`: `k3d`, `kind` or `incluster` |
| `item` | `oom-kill` | Name of the fault, module or challenge, only from the built-in catalog; `external` for anything from an external content root |
| `day` | `2026-12-16` | UTC date, no time |

Events:

| Event | Sent when |
|---|---|
| `init_succeeded` | `labctl init` or `labctl start` finishes with a healthy cluster |
| `fault_resolved` | `labctl incident resolve` reports the injected fault resolved |
| `module_passed` | a learning module's check passes |
| `challenge_passed` | `labctl challenge submit` grades a pass |

These are the same moments where `labctl` already prints a success today, so
the hook points exist (`incident.go`, `learn.go`, `challenge.go`, and
`init_cmd.go` and `start.go` for init).

There is no install ID, user ID or session ID. `first` is decided on the
machine with marker files in `$SNOWOPS_HOME`, the way the one-time success
message is today. That is enough to answer "of the machines that got a
cluster up, how many resolved a first fault" from counts alone, without being
able to follow any one machine.

### What is never sent

- Names of clusters, nodes, hosts, namespaces, users, apps or Kubernetes
  objects.
- File paths, environment variables, command-line arguments, kubeconfig
  contents, or anything read from the cluster.
- Anything from external content roots, including the names of faults or
  modules defined there (they are sent as `external`).
- Error messages or logs. A failed `init` sends nothing; only the absence of an
  `init_succeeded` shows it.
- IP addresses. The receiver does not store them, or any request header other
  than the body's content type.

### Failure

Sending never changes what a command does or prints.

- An event is appended to `$SNOWOPS_HOME/usage-outbox.jsonl` when it happens.
- At the end of the command that recorded it, `labctl` posts the outbox with a
  2 second deadline. Whatever is not acknowledged stays in the outbox and is tried
  at the end of the next command that records an event.
- No retries within a command, no error output, no exit-code change. The outbox
  keeps at most 100 lines; older lines are dropped first, and so is any event
  more than 2 days old, which the receiver refuses.
- With usage counts off, nothing is recorded and no connection is opened.
- `labctl usage off` deletes the outbox.

The wait for the receiver is the only cost, at most 2 seconds, paid only when
counts are on and only by a command that just recorded a success.

### Receiver

- A small HTTPS endpoint run by the maintainers. Its source lives in this
  repository (`tools/usage-receiver/`), so what it stores can be checked
  against what it says it stores.
- It accepts only the fields above, rejects anything else, and writes counts:
  no IP, no user agent, no request headers.
- Maintainers can read the raw events. They are kept for 13 months; after that
  only monthly totals per event, version, OS and profile remain.
- A summary (counts per event and version, per month) can be published in the
  docs, so users see what their counts showed.
- `SNOWOPS_USAGE_URL` points `labctl` at another receiver. Forks and teams that
  run the lab internally can collect their own counts, or point it nowhere.

## Alternatives considered

| Alternative | Why not |
|---|---|
| No usage counts at all (today) | Keeps the default of no outbound calls, which this RFC keeps too. Leaves maintainers with downloads and issues only, so the steps where most people stop stay invisible |
| Opt-out (on by default) | Surprises people who run a local lab precisely to avoid sending things out, and is a poor default for an open-source tool run inside companies |
| An install or user ID | Allows following one machine over time. Counts plus the local `first` flag answer the same first-run questions without it |
| A third-party analytics SDK | A new dependency that sends more than these fields by default, to a party users did not choose |
| Crash and error reporting | Error text can carry cluster names and paths. It also counts failures only, never how many people succeed |
| A survey or a `labctl feedback` command | Useful for why, not for how many. Few people answer, and those who do are the ones who got furthest |

## Impact

- **New code (after acceptance):** a package `internal/usage` (setting, consent
  prompt, outbox, send), a `labctl usage` command group, and one call at each
  existing success point. The standard library's HTTP client is enough: no new
  dependency.
- **Compatibility:** nothing changes for anyone who does not opt in. No change
  to the scenario schema, the content model, the SDK or the HTTP API.
- **Docs:** a reference page with the payload table and the commands, a line
  in the CLI reference, and a short privacy note in the README and the getting
  started guides.
- **Tests:** hermetic, against `httptest`: off by default; never asked without
  a terminal, with `CI` or with `DO_NOT_TRACK`; `labctl usage show` matches
  what is posted; a receiver that is down, slow past the deadline, or refusing
  changes no output or exit code; external content is sent as `external`.

## Open questions

- Should the question come after the first fault is resolved instead of after
  `init`? Later means fewer people asked, but people who have seen the lab
  work.
- Is 13 months the right retention for raw events, or is a shorter window
  enough for release-to-release comparisons?
- Should `labctl doctor` include the usage setting in its output, so a bug
  report shows whether counts were on?
