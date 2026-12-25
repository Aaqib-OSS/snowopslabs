<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)"  srcset="docs/assets/brand/logo-dark.png">
    <source media="(prefers-color-scheme: light)" srcset="docs/assets/brand/logo-light.png">
    <img alt="SnowOps Labs" src="docs/assets/brand/logo-dark.png" width="440">
  </picture>
</p>

<p align="center">
  <em>A flight simulator for platform engineers: a real Kubernetes platform on your laptop, broken on purpose, with your fix graded.</em>
</p>

<p align="center">
  <a href="LICENSE"><img alt="License: Apache-2.0" src="https://img.shields.io/badge/License-Apache_2.0-38bdf8.svg"></a>
  <a href="https://github.com/snowops-oss/snowopslabs/actions/workflows/ci.yaml"><img alt="CI" src="https://github.com/snowops-oss/snowopslabs/actions/workflows/ci.yaml/badge.svg"></a>
  <a href="https://github.com/snowops-oss/snowopslabs/releases"><img alt="Release" src="https://img.shields.io/github/v/release/snowops-oss/snowopslabs?color=818cf8&sort=semver"></a>
  <a href="https://codespaces.new/snowops-oss/snowopslabs/tree/stable?quickstart=1"><img alt="Open in GitHub Codespaces" src="https://img.shields.io/badge/Open_in-Codespaces-24292f?logo=github&logoColor=white"></a>
</p>

**SnowOps Labs is the platform engineering simulator.** Kubernetes is its
first track: one command builds a production-shaped cluster on your laptop,
then breaks it in ways you will meet on call, and grades how you fix it
against the live cluster. Scenarios add real Prometheus, Grafana, Loki, Tempo,
Argo CD, Istio, Kafka and Vault when they need them, not mocks.

<p align="center">
  <img src="docs/assets/demo-cli.gif" width="820"
       alt="labctl walking the scenario catalog, listing the built-in incident library, and validating every declarative file - real command output.">
</p>

## Try it

**In your browser, nothing to install:**
[fix your first outage](https://labs.snowops.net/app/lab/?recorded=crashloop-bad-config).
A config change took an app down; find out why and fix it with `kubectl`. It is
a recorded run, so the usual commands answer with real output from a lab
cluster, and you need no account.

**On your machine, with a real cluster:** macOS, Linux or Windows (in WSL2),
with Docker or without it:

```bash
curl -fsSL https://labs.snowops.net/install.sh | sh
labctl start                                             # a lab and your first broken app, 5 to 10 minutes
```

Four words you will see:

- **Incident:** something broken in your lab that you find and fix; the lab checks your fix.
- **Scenario:** a setup the lab builds for you (tools, an app, objectives), then grades your work on.
- **Challenge:** an incident against the clock, scored on time and hints.
- **Path:** incidents and scenarios in order, each step checked before the next.

When `labctl start` has broken the app, `labctl incident status` tells you
whether you fixed it, and `labctl incident hint` gives a hint when you are
stuck. After your first fix,
take the next incidents in order:

```bash
labctl path start kubernetes-on-call
```

Use Claude, Cursor, VS Code or another AI assistant? It can
[coach you through an incident](docs/getting-started/ai-assistant.md): it starts
one, checks your fix and gives hints, and you do the fixing.

```bash
claude mcp add --scope user snowops-labs -- labctl mcp
```

## What you need

2 CPUs and 4 GB of memory for Docker, about 10 GB of free disk, and `git`.
`labctl start` installs Docker and the other tools if they are missing. What
it may ask of you, by OS:

- **Linux:** Docker needs sudo or the `docker` group. If labctl installs
  Docker, it uses sudo once and adds you to the group, then asks you to log out
  and back in.
- **macOS:** if Homebrew is missing, labctl installs it, and Homebrew may ask
  for your password once. Docker runs in colima, which labctl sets up
  (Docker Desktop works too).
- **Windows:** run everything inside Ubuntu on WSL2, never in PowerShell.
  Support is early: [tell us what breaks](https://github.com/snowops-oss/snowopslabs/issues).
- **GitHub Codespaces:** nothing to install, but `*.localhost` lab links do not
  open from your browser (forward a port instead), and Grafana arrives with a
  scenario.

Your OS in detail: [macOS](docs/getting-started/macos.md) ·
[Linux](docs/getting-started/linux.md) ·
[Windows (WSL2)](docs/getting-started/wsl.md) ·
[GitHub Codespaces](docs/getting-started/codespaces.md).

2 CPU / 4 GB runs one scenario at a time. 4 CPU / 6 GB runs a couple together,
or the heavier ones (Kafka, service mesh, GitOps), and 8 GB runs several.
Per-scenario figures: [Resources](docs/resources.md).

**Status:** stable releases ship on the `stable` branch, with every incident
checked against a live cluster each night. What comes next is on the
[roadmap](docs/ROADMAP.md); bugs and ideas go in
[issues](https://github.com/snowops-oss/snowopslabs/issues).

## The four loops

| Loop | What you do | Command |
|---|---|---|
| **Build** | Stand up a cluster and install a real platform stack from swappable providers | `labctl start --full` |
| **Simulate** | Activate a scenario with objectives and checks that grade your work | `labctl scenario up <name>` |
| **Break** | Inject a reversible incident while traffic flows and alerts fire | `labctl incident inject <name>` |
| **Measure** | Grade the outcome: checks passed, time to resolve, hints used | `labctl scenario verify <name>` |

Incidents are injected into the real systems, so the signal you debug is the
signal you would see in production.

## Who it is for

- **An engineer learning Kubernetes operations:** work through a path, then
  debug each kind of failure without help.
- **A platform team choosing a tool:** swap a provider, run the same scenario on
  both, and compare the results.
- **An SRE running a game day:** inject incidents, unnamed if you like, and
  measure time to resolve across sessions ([game day](docs/game-day.md)).
- **A lead assessing skills:** run timed challenges with the same incidents,
  grading and par time for everyone.

## What you can practise

Every scenario and incident ships today and is graded by checks against the
live cluster. `labctl scenario list`, `labctl incident list`,
`labctl challenge list` and `labctl path list` show them all.

- **[Scenarios](docs/scenarios.md):** observability and SLO alerts, autoscaling
  with KEDA, cost right-sizing, LLM inference serving, GitOps with Argo CD,
  environment promotion, an Istio canary, a Gateway API migration, Kyverno and
  cert-manager, Vault secret rotation, supply-chain signing, Chaos Mesh, a Kafka
  consumer falling behind, and node-drain, cluster-upgrade and backup-restore
  drills on live traffic.
- **[Incidents](docs/incidents.md):** for example `dns-egress-blocked` (every pod
  is Ready, and requests that call the upstream fail), `stray-pod-behind-service`
  (a steady fraction of requests fails while the app's error panel is flat),
  `cpu-throttling` (p99 in seconds on a nearly idle node) and
  `missing-secret-key` (no pod starts and there are no logs to read).
- **[Challenges](challenges/README.md):** timed incidents, such as
  `on-call-shift`, which lands two unnamed incidents at once.
- **[Paths](learn/README.md):** `kubernetes-foundations` (from no cluster to a
  first fix) and `kubernetes-on-call` (nine incidents, beginner first, then
  `on-call-shift`).

## See it in action

Every asset below is real `labctl` output and the actual embedded UI.

**Inspect a scenario before you run it.** `labctl scenario info` shows what a
scenario installs: its stages, objectives, the checks that grade you, and
commands to explore with:

<p align="center">
  <img src="docs/assets/demo-scenario-info.gif" width="860"
       alt="labctl scenario info observability-sre: prerequisites, staged installs, objectives, checks, and explore commands.">
</p>

**Drive it from a browser.** `labctl ui` serves a web dashboard at
`http://localhost:3939`, built into the same binary:

<picture>
  <source media="(prefers-color-scheme: dark)"  srcset="docs/assets/ui-scenarios.png">
  <source media="(prefers-color-scheme: light)" srcset="docs/assets/ui-scenarios-light.png">
  <img alt="SnowOps Labs web dashboard - the scenario catalog, with category tags and one-click activation." src="docs/assets/ui-scenarios.png">
</picture>

More of the dashboard (click a thumbnail for full size):

| Incident library | Platform components | Operate hub |
|---|---|---|
| [<img src="docs/assets/ui-incidents.png" alt="Incident library - reversible incidents with severity and verified badges">](docs/assets/ui-incidents.png) | [<img src="docs/assets/ui-platform.png" alt="Platform components grouped by category, each installable with one click">](docs/assets/ui-platform.png) | [<img src="docs/assets/ui-dashboard.png" alt="Dashboard: cluster status, platform components, and app controls (shown before labctl start, so the cluster reads Disconnected)">](docs/assets/ui-dashboard.png) |

**Watch the setup.** A [video walkthrough on YouTube](https://www.youtube.com/watch?v=XtItNiMiQy8)
explains what the lab is and sets it up on a Mac, following the same steps
as [Install](#install).

## How it compares

| Option | What it leaves out |
|---|---|
| Browser-based labs | Small clusters with no observability stack and no realistic failures |
| Certification courses (CKA/CKAD) | They test what you know, not how you respond to an incident under time pressure |
| Internal game days | Setup costs so much that they happen once or twice a year |

## What's inside

| Layer | What it does |
|---|---|
| **Runtimes** | `k3d` (the default), `kind` (headless, used in CI), `incluster` (a shared team server) |
| **Platform** | Ingress (Traefik/Nginx), monitoring (Prometheus + Grafana), logging (Loki), tracing (Tempo), GitOps (Argo CD), mesh (Istio/Linkerd), data (Kafka/Postgres), secrets (Vault/ESO), autoscaling (KEDA), cost (OpenCost), security (Kyverno, cert-manager), chaos (Chaos Mesh) |
| **Scenarios** | Declarative labs with objectives and checks that grade your work |
| **Incidents** | Reversible production failures with progressive hints and time-to-resolve measurement |
| **Learn** | Ordered paths that chain scenarios and incidents into a curriculum |
| **Challenges** | Timed, graded runs scored on par time and hints used |
| **Apps** | `go-api` (HTTP, metrics, tracing), `java-api` (the same contract on the JVM), `echo-server` (HTTP + Redis), or [your own](docs/reference/cli/apps.md) |
| **CLI + UI** | `labctl`: one binary with the web dashboard built in |

## Install

```bash
curl -fsSL https://labs.snowops.net/install.sh | sh
labctl start
```

The installer puts the latest `labctl` in `~/.local/bin`, checks its checksum
and needs no sudo. Then `labctl get` downloads the lab to `~/snowopslabs`.
That folder is a git clone of the latest release: every manifest, Helm values
file, scenario and incident is a file you can open, read and change. `labctl`
finds it from any directory. You need `git`; the installer says how to get it
if it is missing. No Docker yet is fine: `labctl start` installs it.

If `~/.local/bin` is not on your `PATH` yet, the installer prints one command
that adds it to the right startup file for your shell. On macOS and a Linux
desktop it registers `labctl` for `snowops://start/<incident>` links, which start
that incident in your lab after you press Enter
([`open-link`](docs/reference/cli/lifecycle.md#open-link); skip with
`SNOWOPS_NO_LINK=1`). To enable shell tab-completion, see
[Shell completion](docs/reference/cli/index.md#shell-completion).

On Windows, open your WSL2 distro (Ubuntu) and run both commands there.

### With Homebrew

On macOS or Linux with [Homebrew](https://brew.sh):

```bash
brew install snowops-oss/tap/snowopslabs
labctl start
```

The package is `snowopslabs` and installs the `labctl` command; the `labctl`
formula in Homebrew itself is an unrelated tool. `labctl start` offers to
download the lab to `~/snowopslabs`. After
`brew upgrade snowopslabs`, run `labctl get --upgrade` to bring the lab to the same
release. Homebrew does not register `snowops://` links; `install.sh` does.

### Prefer to clone it yourself?

Clone the latest release anywhere you like, then run its installer:

```bash
git clone --branch stable https://github.com/snowops-oss/snowopslabs.git
cd snowopslabs
./install.sh
labctl start
```

`stable` always points at the latest release; to pin one, clone with
`--branch vX.Y.Z` (see [releases](https://github.com/snowops-oss/snowopslabs/releases)).
Run from a clone, `install.sh` downloads the `labctl` that matches it and
records where the clone is. On Windows, clone inside WSL2, in your Linux home
(`cd ~`), not under `/mnt/c`.

To skip installing anything,
[open the lab in GitHub Codespaces](https://codespaces.new/snowops-oss/snowopslabs/tree/stable?quickstart=1).
It builds the lab in a 2-core codespace on your GitHub account with the same
`install.sh` and `labctl start` ([details](docs/getting-started/codespaces.md)).

## Your first lab

```bash
labctl start
```

`start` builds a lean lab if there is none, deploys the app, breaks it and
tells you where to begin: your first incident, with the commands that help.
Every step is safe to re-run, so run it again after a reboot. The lean lab is
the cluster and ingress, with no metrics or Grafana. Pass an incident name to
pick another (`labctl start oom-kill`; `labctl incident list` shows them all).

```bash
labctl incident status                       # whether it is fixed
labctl incident hint                         # the next hint, when you are stuck
labctl ui                                    # the dashboard, http://localhost:3939
```

After your first fix, the next step is the `kubernetes-on-call` path: nine
incidents in the order an on-call engineer meets them, beginner first, then a
timed challenge. Each step is checked before the next.

```bash
labctl path start kubernetes-on-call
labctl path next kubernetes-on-call         # check the current step and move on
```

### Scenarios

A scenario builds a setup on your lab (the tools, the app, the objectives)
and grades your work against the live cluster. `labctl scenario up <name>`
first checks the scenario fits in Docker's memory and, if not, tells you what
to stop or how to resize. Then it lists what the scenario needs that your lab
does not have yet, with the memory it takes, and asks before adding it
(`--yes` answers for you in a script). Three good first scenarios that run in 4 GB:

- `env-promotion`: build versioned images and promote one from dev to staging to prod.
- `cost-right-sizing`: read reserved against used in OpenCost and size requests to the measured peak.
- `autoscaling-under-load`: watch KEDA scale an app on request rate through a spike and back.

```bash
labctl scenario show env-promotion           # what it needs, its objectives and checks
labctl scenario up env-promotion             # asks before adding what it needs
labctl scenario verify env-promotion         # how you're doing
labctl scenario down env-promotion           # when you're done
```

The cluster is yours: `kubectl` and `helm` work against it directly. Lab URLs
look like `http://grafana.snowops.localhost` and need no hosts-file edits.
With rootless Docker on Linux they use port 8080
([Linux](docs/getting-started/linux.md#rootless-docker)). On WSL, if your
Windows browser does not resolve them, use nip.io
([WSL](docs/getting-started/wsl.md#ingress-hostnames-do-not-resolve-snowopslocalhost-or-custom-domains)).
In Codespaces, forward a port ([Codespaces](docs/getting-started/codespaces.md#reach-grafana-and-other-web-uis)).

For the full lab, with Prometheus and Grafana from the start, run
`labctl start --full`. It checks your machine, installs what is missing,
starts Docker at the right size, creates the cluster, installs Traefik,
Prometheus and Grafana, then gives you your first incident. The first run
downloads a few hundred MB and takes about five to ten minutes. If anything is wrong (Docker too small, a
stalled download, a pod that won't start), it stops and says how to fix it.

Next: [Using the lab](docs/getting-started/using-the-lab.md) covers changing
what the lab installs, bringing it back after a reboot, upgrading,
configuration and uninstalling.

## When something goes wrong

The errors say what to do. The most common:

| You see | Do this |
|---|---|
| `docker is too small for the lab` | Resize Docker with the command printed, then `labctl start`. |
| The dashboard or `labctl status` says the cluster is unreachable | Docker or colima is stopped, usually after a reboot. Run `labctl start`. |
| `Not enough memory for <scenario>` | Run the commands it prints to free memory, or resize Docker as printed. |
| `No lab found on this machine` or `could not find your lab` | Run `labctl get` to download it, or `./install.sh` in your own clone. |

Everything else, by symptom: [Troubleshooting](docs/troubleshooting.md).

## Privacy

`labctl` sends nothing about you unless you say yes. After your first lab comes
up, in a terminal, it asks once whether to send a few anonymous counts, such as
"a lab came up" or "an incident was resolved". The default is no. Turn them on
or off with `labctl usage on` and `labctl usage off`, and see exactly what
would be sent with `labctl usage show`. The fields, and what is never sent, are
in [Usage counts](docs/reference/usage-counts.md).

## Documentation

| | |
|---|---|
| [Getting started: macOS](docs/getting-started/macos.md) · [Linux](docs/getting-started/linux.md) · [WSL2](docs/getting-started/wsl.md) · [Codespaces](docs/getting-started/codespaces.md) | Installing and running on your OS, or in the browser |
| [Using the lab](docs/getting-started/using-the-lab.md) | Everyday commands, changing the lab, upgrading, configuration, uninstalling |
| [Use the lab from your AI assistant](docs/getting-started/ai-assistant.md) | Add `labctl mcp` to Claude, Cursor, VS Code, Codex or Gemini CLI |
| [Scenario catalog](docs/scenarios.md) | Every scenario, what it teaches and what it needs |
| [Incident library](docs/incidents.md) | Every incident, what breaks and the challenges built on them |
| [Running a game day](docs/game-day.md) | A team session on one shared lab: setup, rounds, rescue and review |
| [Learning paths](learn/README.md) · [Challenges](challenges/README.md) | Guided modules, and timed graded runs |
| [CLI reference](docs/reference/cli/index.md) | Every `labctl` command and flag |
| [Resources](docs/resources.md) | How much CPU and memory each scenario needs |
| [Troubleshooting](docs/troubleshooting.md) | Fixes by symptom |
| [Product](docs/PRODUCT.md) · [Roadmap](docs/ROADMAP.md) | What SnowOps Labs is for, and what comes next |
| [Setup video](https://www.youtube.com/watch?v=XtItNiMiQy8) | What SnowOps Labs is and how to set it up locally, on YouTube |

## Contributing

The easiest first contribution is content: a new incident or scenario is YAML
plus a shell script, with no Go to write. Start with
[your first scenario](docs/authoring/first-scenario.md), pick up a
[good first issue](https://github.com/snowops-oss/snowopslabs/labels/good%20first%20issue),
and read [CONTRIBUTING](CONTRIBUTING.md) for working on labctl itself.

## License

Apache-2.0 - see [LICENSE](LICENSE), [NOTICE](NOTICE) and
[TRADEMARKS.md](TRADEMARKS.md).
