# Using the lab

Day-to-day use of a lab you have already built: changing what it installs,
bringing it back after a reboot, upgrading, configuring and uninstalling.
Building it the first time is in the [README](../../README.md#install) and
the guide for your OS.

## Everyday commands

| You want to… | Run |
|---|---|
| Go from nothing to a first broken app to fix | `labctl start [incident]`: builds a lean lab if there is none, deploys the app, starts the incident (default `crashloop-bad-config`) and prints how to begin. Safe to re-run |
| Take the next incidents in order, after your first fix | `labctl path start kubernetes-on-call`, then `labctl path next kubernetes-on-call` after each step ([After your first fix](#after-your-first-fix)) |
| Bring the lab back after a reboot | `labctl start`: it starts Docker, restarts the cluster and waits for it, keeping your apps and scenarios |
| Build the full lab, with metrics and Grafana | `labctl start --full`; or add monitoring to a lean lab later with `labctl platform up monitoring/metrics/prometheus` and `labctl platform up monitoring/grafana` |
| See what is running and whether it is healthy | `labctl status` (or the dashboard) |
| Run several scenarios at once | Start them one after another; labctl stops you, with the fix, if Docker has no room left |
| Clear the lab and start again | `labctl reset` keeps the cluster and removes the rest; `labctl reset --rebuild` deletes the cluster and builds it again |
| Upgrade | See [Upgrade](#upgrade) below |
| Check your machine | `labctl doctor` |
| Turn anonymous usage counts on or off | `labctl usage on`, `labctl usage off` ([Usage counts](#usage-counts)) |

Every command and flag is in the [CLI reference](../reference/cli/index.md).

## After your first fix

The next step is the `kubernetes-on-call` path: nine incidents in the order an
on-call engineer meets them, beginner first, then the timed `on-call-shift`
challenge. A step passes when you fixed the incident yourself;
`labctl incident resolve` undoes it for you, so it does not count.

```bash
labctl path start kubernetes-on-call
labctl path next kubernetes-on-call --show-only   # what the current step asks
labctl path next kubernetes-on-call               # check it and move on
labctl path progress kubernetes-on-call
```

The [paths](../../learn/README.md) page lists every path.

## Usage counts

Usage counts are off unless you turn them on. After the first `labctl start` that succeeds, in a terminal, `labctl` asks once whether to send
a few anonymous counts to the maintainers. Enter or `n` keeps them off. It
never asks in a script, in CI or with `DO_NOT_TRACK=1` set.

```bash
labctl usage show     # the exact JSON that would be sent; sends nothing
labctl usage on
labctl usage off      # also deletes anything not yet sent
```

The fields and what is never sent are in [Usage counts](../reference/usage-counts.md).

## Scenarios

A scenario builds a setup on your lab (the tools, the app, the objectives)
and grades your work against the live cluster with checks.
`labctl scenario up <name>` first checks the scenario fits in Docker's memory
and, if not, tells you which scenario to stop or how to give Docker more.
Then it lists any platform component or app the scenario needs that your lab
does not have, with the memory each adds, and asks before adding them; `--yes`
adds them without asking. `labctl scenario info <name>` shows all of this
before you start, and the dashboard's scenario cards show what each one needs.

Three good first scenarios that run in 4 GB:

- `env-promotion`: build versioned images and promote one from dev to staging to prod.
- `cost-right-sizing`: read reserved against used in OpenCost and size requests to the measured peak.
- `autoscaling-under-load`: watch KEDA scale an app on request rate through a spike and back.

```bash
labctl scenario up env-promotion   # asks before adding what it needs
labctl scenario verify env-promotion       # how you're doing
labctl scenario down env-promotion         # when you're done
```

Every scenario, what it teaches and what it needs: [Scenario catalog](../scenarios.md).

## Lab URLs

Lab URLs look like `http://grafana.snowops.localhost`: the service, the lab's
name, then `localhost`. Every browser resolves `*.localhost` to your own
machine, so they work with no hosts-file edits on macOS and Linux. If port 80
is taken, the lab uses a free port and every URL it prints includes it.

- **Rootless Docker** cannot bind port 80, so the ingress is on 8080 and URLs
  look like `http://grafana.snowops.localhost:8080`
  ([Linux](linux.md#rootless-docker)).
- **WSL:** a Windows browser usually opens them as they are. If it does not
  resolve them, set `DOMAIN_SUFFIX=127.0.0.1.nip.io`
  ([WSL](wsl.md#ingress-hostnames-do-not-resolve-snowopslocalhost-or-custom-domains)).
- **Codespaces:** the names resolve only inside the codespace, so forward a
  port to open a web UI in your browser
  ([Codespaces](codespaces.md#reach-grafana-and-other-web-uis)).

## Change what the lab installs

Open your clone in your editor. What a scenario installs is in
`scenarios/<name>/` (manifests, scripts, checks), each platform component's
Helm values in `platform/<category>/<provider>/values.yaml`, and each incident in
`incidents/<name>/`. `labctl scenario info <name>` lists what a scenario uses.

Work on a branch of your own, so upgrades merge cleanly and you can always get
back to the original:

```bash
git switch -c my-experiments
```

| You want to… | Do |
|---|---|
| Try a change on the live cluster | `kubectl edit` / `kubectl apply`; `labctl scenario down` then `up` puts the scenario back |
| Change how something is built | Edit its manifest or values file, then `labctl platform up <component>` or `labctl scenario up <name>` |
| See what you changed | `git diff` |
| Undo it | `git restore .`, then `labctl reset --rebuild` if the cluster needs rebuilding |
| Keep it | `git commit` |
| Check your edits are valid | `labctl validate` |

## Bring your own app

Add `apps/<name>/` with an `app.env`; it then shows up in `labctl app list`
and can be bound to scenarios and incidents with `--app <name>`. The contract an
app has to meet is in [apps](../reference/cli/apps.md).

## Configuration

`labctl` reads `.env` in your clone (`install.sh` creates it from
`config/.env.example`):

```bash
LAB_CPUS=2          # size colima is started at (macOS)
LAB_MEMORY=4
INGRESS_PROVIDER=traefik
METRICS_PROVIDER=prometheus
```

Every key is described in `config/.env.example`. An environment variable wins
over `.env`, and `.env` over the profile's `runtime.env`; the full order, and
how labctl finds the lab, are in
[Configuration](../reference/cli/index.md#configuration).

## Upgrade

From your clone, on your own branch:

```bash
git fetch origin
git merge origin/stable      # your changes are kept; git stops on a conflict
./install.sh                 # the labctl that matches
```

With labctl from the one-line installer, run it again: it installs the latest
labctl and moves the lab in `~/snowopslabs` to the same release.

```bash
curl -fsSL https://labs.snowops.net/install.sh | sh
```

With labctl from Homebrew, upgrade labctl first and bring the lab after it:

```bash
brew upgrade snowopslabs
labctl get --upgrade         # your edits are kept; it stops if one is in the way
```

If you have uncommitted changes, commit or stash them first. When labctl and
your clone come from different releases, every command says so and prints the
fix. Each [release](https://github.com/snowops-oss/snowopslabs/releases) says
whether anything needs rebuilding after the merge.

## Uninstall

```bash
labctl teardown                      # delete the cluster
labctl hosts remove                  # only if you added hosts entries for an older lab
rm -rf ~/.snowops ~/.local/bin/labctl
rm -rf snowopslabs                   # your clone, once you no longer need your changes
colima delete --data                 # macOS only, if you no longer need colima's VM and its images
```

`~/.snowops` holds labctl's state for the cluster (active scenarios, history,
progress); it lives outside your clone, so deleting or re-cloning the lab
loses none of it.
