# Something is broken. Fix it.

This codespace has a small Kubernetes lab in it, with one app deployed and one
fault injected. Your job is to find the fault and fix it, as you would on call.

**First visit?** The lab is still being built while you read this, which takes a
few minutes. The terminal below shows each step, then your brief.

## Your first ten minutes

When the brief is there, type these in a terminal (the **+** opens a new one):

```bash
kubectl get pods -A          # 1. look: which pod is not healthy?
labctl incident hint         # 2. stuck? each hint says a little more
labctl incident status       # 3. checks your fix against the live cluster
```

Fix it any way you like: `kubectl edit`, `kubectl rollout undo`, a new
manifest. The check looks at the cluster, not at what you typed.

Prefer to click? The **labctl dashboard** has the same incident and its guide.
Open the **Ports** tab next to the terminal, then the globe on that row.

## Where to go next

| | What | Time | Start it with |
|---|---|---|---|
| 1 | **Your first incident**, already running | 10 min | `labctl incident status` |
| 2 | **The troubleshooting path**: nine incidents an on-call engineer meets, then a timed shift | 2 to 3 h | `labctl path start kubernetes-on-call` |
| 3 | **A timed challenge**: restore a broken deploy, with a score | 8 min | `labctl challenge start restore-broken-deploy` |
| 4 | **A platform build**: promote a release from dev to prod, graded step by step | 30 min | `labctl scenario up env-promotion` |
| 5 | **Anything you like**: a random incident, or pick one from the list | | `labctl incident inject --random` |

One incident runs at a time. `labctl incident resolve` undoes the current one.

`labctl path progress` shows how far you are. `labctl incident list`,
`labctl scenario list` and `labctl challenge list` show everything there is.

## Good to know

- **Free hours.** A codespace uses your GitHub account's free monthly hours
  while it runs. Stop it when you are done, at
  [github.com/codespaces](https://github.com/codespaces). Your lab is kept, and
  GitHub stops an idle codespace by itself.
- **Machine size.** Two cores run every step above. Pick four when you create a
  codespace for the heavier scenarios (Kafka, service mesh, GitOps).
- **Links to `*.snowops.localhost`** open only inside the codespace. The
  [Codespaces guide](../docs/getting-started/codespaces.md) shows how to reach
  Grafana.
- **On your own machine** the lab is the same, with no hours to count:
  [macOS](../docs/getting-started/macos.md),
  [Linux](../docs/getting-started/linux.md),
  [Windows (WSL2)](../docs/getting-started/wsl.md).
