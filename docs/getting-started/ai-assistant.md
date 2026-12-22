# Use the lab from your AI assistant

Add SnowOps Labs to Claude, Cursor, VS Code, Codex or Gemini CLI, and ask it for
an incident. It breaks your lab, tells you the symptom, checks your fix against
the live cluster and gives a hint when you ask. You do the fixing. Everything
runs on your computer, with the assistant you already have.

This needs labctl 1.16 or later (`labctl --version`).

## Add it

Install labctl first, unless you use the Claude Desktop extension:

```bash
curl -fsSL https://labs.snowops.net/install.sh | sh
```

Then add it to your assistant once:

| Assistant | How |
|---|---|
| Claude Code | `claude mcp add --scope user snowops-labs -- labctl mcp` |
| Codex | `codex mcp add snowops-labs -- labctl mcp` |
| Gemini CLI | `gemini mcp add --scope user snowops-labs labctl mcp` |
| VS Code | `code --add-mcp '{"name":"snowops-labs","command":"labctl","args":["mcp"]}'` |
| Cursor | Add the entry below to `~/.cursor/mcp.json` |
| Claude Desktop | Download `snowops-labs.mcpb` from the [latest release](https://github.com/snowops-oss/snowopslabs/releases/latest) and open it. labctl is inside. |

Any other assistant that supports MCP takes the same entry:

```json
{
  "mcpServers": {
    "snowops-labs": {
      "command": "labctl",
      "args": ["mcp"]
    }
  }
}
```

If the assistant says it cannot find `labctl`, use the full path that
`command -v labctl` prints.

On Windows the lab runs in WSL2. For an assistant that runs in Windows, use the
command `wsl` with the arguments `bash`, `-lc` and `labctl mcp`.

## Ask for an incident

> Start a beginner SnowOps Labs incident and coach me through it.

The first one takes 5 to 10 minutes, because it downloads and builds the lab.
Leave the assistant open while it does. The next ones use the lab you have. Then:

1. Read the symptom and look around with `kubectl` in your own terminal.
   `labctl status` prints the lab's context.
2. Tell the assistant what you see. Ask it what a field or a command means.
3. Make the change yourself, and ask it to check.
4. Stuck? Ask for a hint. Hints are recorded with your result, so it asks you
   first.

For a harder one, ask for a surprise incident: neither you nor the assistant is
told what it is.

Fixed your first one? [Tell us how it went](https://github.com/snowops-oss/snowopslabs/discussions)
and help pick the track that comes after Kubernetes.

## What it can do

It can list incidents, start one, check it, reveal a hint, undo it and read the
lab's health. It has no tool that applies a fix or shows the solution. The tools
and the commands they run are in the [reference](../reference/cli/mcp.md).

If your assistant can also run shell commands, it could fix the incident by
itself. The server tells it not to. If it does anyway, say "coach me, don't
change the cluster".

## Remove it

`claude mcp remove snowops-labs`, `codex mcp remove snowops-labs`, or delete the
entry from the configuration file. The lab stays; `labctl teardown` removes it.
