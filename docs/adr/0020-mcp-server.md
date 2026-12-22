# ADR 0020: `labctl mcp` lets an assistant coach, and runs labctl commands to do it

**Status:** Accepted
**Date:** 2026-12-22

## Context

Many learners work with an AI assistant beside their terminal. Without a
connection to the lab, the assistant does not know which incident is active,
cannot say whether a fix worked, and tends to answer with the fix, which ends
the practice. The Model Context Protocol (MCP) is how assistants connect to
local tools, and it needs only a program that speaks JSON-RPC on standard input
and output.

Two properties of the lab shape the design:

- Every operation has rules that live in the CLI layer: one active incident, a
  silent incident is never named, hints are recorded, prerequisites are
  installed first, and each script goes through the run engine.
- A first lab takes 5 to 10 minutes to build. Assistants give up on a tool call
  after about a minute.

## Decision

- `labctl mcp` serves MCP over standard input and output, with the official Go
  SDK (`github.com/modelcontextprotocol/go-sdk`).
- Each tool runs one labctl command as a separate process. The tools add no
  behaviour, so a rule changed in a command changes for the assistant too, and
  nothing a command prints can reach the protocol stream.
- The server coaches. Its instructions tell the assistant to give the symptom
  and let the learner fix it. No tool applies a fix, shows the solution or takes
  a command to run.
- `start_incident` waits 45 seconds, then answers that the lab is still being
  built. The build goes on for as long as the assistant is connected, and the
  next call says how it ended.
- A release carries one bundle (`.mcpb`) with labctl for every target, and is
  published to the MCP Registry as `io.github.snowops-oss/snowopslabs`.

## Alternatives considered

| Alternative | Why rejected |
|---|---|
| Call the engines in-process | The commands print to standard output and keep their state in the process, so each would need rework to keep protocol messages clean and to serve more than one call. |
| Put the tools behind the HTTP API of `labctl ui` | The learner would have to keep a server running, and a local client would need its address. |
| Offer a tool that shows the solution or applies the fix | The learner asked for practice. `labctl incident solution` is one command away for the person who wants it. |
| Write the protocol by hand | The SDK follows the protocol's versions, which change several times a year. |

## Consequences

- labctl gains the SDK and its schema library as dependencies, about 3 MB of
  binary.
- An assistant with its own shell can still run `kubectl`. The server can ask it
  to coach, and cannot enforce it.
- A new tool is a labctl command first. Its name, description and hints
  (read-only, destructive) are part of the CLI surface.
