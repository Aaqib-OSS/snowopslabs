# AI assistant

## `labctl mcp`

Serves the lab to an AI assistant over the
[Model Context Protocol](https://modelcontextprotocol.io), on standard input and
output. The assistant starts it; you do not run it in a terminal. How to add it
to yours: [Use the lab from your AI assistant](../../getting-started/ai-assistant.md).

```bash
claude mcp add --scope user snowops-labs -- labctl mcp
```

It takes no arguments and no flags of its own. `--project-dir` before `mcp`
names the lab when it is not the one labctl finds by itself.

## Tools

Each tool runs one labctl command as a process of its own, so the rules are the
ones a terminal has: one incident at a time, checks against the live cluster,
and hints that count.

| Tool | Runs | What the assistant gets |
|---|---|---|
| `list_incidents` | `labctl incident list -o json` | Name, title, symptom, level, minutes and which one is active. `level` keeps one level. |
| `start_incident` | `labctl start --yes [name]` | The symptom, once the app is broken. With `surprise`, it runs `labctl incident inject --random --silent --deploy-prereqs` and nobody is told which incident it is. |
| `check_incident` | `labctl incident status` | Whether your fix worked. A resolved incident is recorded with its time and hints. |
| `get_hint` | `labctl incident hint` | The next hint, recorded with your result |
| `reset_incident` | `labctl incident resolve` | The app put back. The incident is recorded as not solved. |
| `lab_status` | `labctl status` | Whether the cluster, ingress, platform and apps are healthy |

`list_incidents` and `lab_status` are marked read-only, so an assistant may run
them without asking you. `reset_incident` is marked destructive.

There is no tool that applies a fix, shows the solution or runs a command of the
assistant's choosing. The server also tells the assistant to coach: give the
symptom, let you run the commands, and ask before it reveals a hint. An
assistant that has a shell can still run `kubectl` by itself; the server cannot
stop that, so tell it if it does.

The `practise` prompt starts an incident and asks for coaching, with an optional
`level`.

## A first start

With no lab on the machine, `start_incident` downloads one to `~/snowopslabs`,
installs the tools that are missing and builds it, as `labctl start --yes` does.
That takes 5 to 10 minutes, and most assistants give up on a call after about
one. So the tool answers after 45 seconds that the lab is still being built, the
build goes on, and `check_incident` says when the incident is ready, or why the
build stopped.

The build ends with the assistant: close it and the build stops. The next start
carries on from there.

## What it sends

Nothing. The server talks only to the assistant that started it. What the
assistant sends to its own provider is between you and them, and includes the
text of the incidents you do. labctl's [usage counts](../usage-counts.md) stay
off unless you turned them on.
