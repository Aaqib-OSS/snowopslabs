# Usage counts

`labctl` can send a few anonymous counts to the SnowOps Labs maintainers. They
show which first steps work and where people get stuck. They are **off unless
you turn them on**, and the lab behaves the same either way.

The design and the reasons for it are in
[RFC 0003](../rfcs/0003-opt-in-usage-counts.md).

## Turning them on and off

After the first `labctl start` that succeeds, in a terminal,
`labctl` asks once:

```text
Send anonymous usage counts to the SnowOps Labs maintainers? They show
which first steps work and where people get stuck. See what is sent with
`labctl usage show`. [y/N]
```

Only `y` or `yes` turns them on. Enter, anything else or end of input means no.
The answer is saved in `$SNOWOPS_HOME/usage.json` (`~/.snowops/usage.json` by
default), so the question never comes back on that machine:

```json
{"enabled":false,"asked":true}
```

`labctl` never asks when stdin or stdout is not a terminal, when `CI` is set,
when `DO_NOT_TRACK=1` is set or when `SNOWOPS_USAGE=off` is set. In those cases
it saves nothing, so a later run in a terminal can still ask.

| Command | What it does |
|---|---|
| `labctl usage on` | Start sending. |
| `labctl usage off` | Stop, and delete anything not yet sent. |
| `labctl usage status` | On or off, where the setting lives and where counts go. |
| `labctl usage show` | Print the exact JSON sent for each event. Sends nothing. |

`labctl doctor` also prints one line saying whether counts are on, so a bug
report shows it.

`SNOWOPS_USAGE=off` and `DO_NOT_TRACK=1` turn counts off for that process,
whatever was saved. They change nothing in the saved setting.

## What is sent

One JSON object per event. These are all the fields:

| Field | Example | Meaning |
|---|---|---|
| `event` | `init_succeeded` | One of the events below. |
| `first` | `true` | The first time this event happened on this machine. |
| `version` | `1.13.0` | The `labctl` version. |
| `os` | `linux` | The operating system. |
| `arch` | `arm64` | The CPU architecture. |
| `profile` | `k3d` | The runtime profile: `k3d`, `kind` or `incluster`. |
| `item` | `oom-kill` | The incident, module or challenge name. Left out for `init_succeeded`. |
| `day` | `2026-12-16` | The UTC date, with no time. |

`item` is a name from the lab's own catalog. Anything from an external content
root (`SNOWOPS_CONTENT_PATH`) is sent as `external`.

| Event | Sent when |
|---|---|
| `init_succeeded` | `labctl start` finishes with a healthy cluster. |
| `fault_resolved` | `labctl incident status` reports the incident resolved. |
| `module_passed` | `labctl path next` passes a module's check. |
| `challenge_passed` | `labctl challenge submit` grades a pass. |

`labctl incident resolve` is the escape hatch that puts the lab back. It does
not count.

There is no install ID, user ID or session ID. `first` is decided on your
machine with marker files named `usage-first-<event>` in `$SNOWOPS_HOME`.

## What is never sent

- Names of clusters, nodes, hosts, namespaces, users, apps or Kubernetes objects.
- File paths, environment variables, command-line arguments, kubeconfig
  contents or anything read from the cluster.
- Anything from an external content root, including the names of incidents or
  modules defined there. They are sent as `external`.
- Error messages or logs. A failed `labctl start` sends nothing.
- Your IP address. The receiver does not store it, or any request header other
  than the content type. `labctl` sends no user agent.

## When it is sent

An event is appended to `$SNOWOPS_HOME/usage-outbox.jsonl` when it happens. At
the end of that command, `labctl` posts the outbox with a 2 second deadline.
What the receiver does not acknowledge stays in the outbox and goes out at the
end of the next command that records an event.

- Sending never changes what a command prints or its exit code. It prints
  nothing, even when it fails.
- There are no retries within a command.
- The outbox keeps at most 100 lines. The oldest go first.
- An event that could not be sent within 2 days is dropped. The receiver does
  not take older ones.
- With counts off, nothing is recorded and no connection is opened.
- The only cost is the wait for the receiver: usually under a second, and never
  more than 2 seconds. Only a command that just recorded a success pays it, and
  only when counts are on.

## Pointing them somewhere else

`SNOWOPS_USAGE_URL` sets the address `labctl` posts to. The default is
`https://usage.labs.snowops.net/v1/events`. A fork or a team running the lab
internally can run its own receiver and set it. An empty value sends nowhere:
nothing is recorded or queued.

```bash
export SNOWOPS_USAGE_URL=https://usage.example.internal/v1/events
export SNOWOPS_USAGE_URL=        # send nowhere
```

The receiver takes `POST /v1/events` with a JSON array of 1 to 100 event
objects and the content type `application/json`, and answers `202`. Its source
is in `tools/usage-receiver` in this repository, so what it stores can be
checked against what this page says.
