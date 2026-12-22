# Getting started on macOS

Works on Apple Silicon and Intel Macs. Open Terminal and run:

```bash
curl -fsSL https://labs.snowops.net/install.sh | sh
labctl start
```

With Homebrew, `brew install snowops-oss/tap/snowopslabs` installs labctl instead of
the first command.

The rest of this page says what you need and what these two commands do.

## What you need

- **Homebrew.** If you don't have it, `labctl start` installs it; that is the one
  step that asks for your password.
- **2 CPUs and 4 GB of memory for Docker**, more to run several scenarios at
  once ([Resources](../resources.md)).
- **About 10 GB of free disk.**

You don't need Docker Desktop. `labctl start` installs
[colima](https://github.com/abiosoft/colima), a lightweight Docker VM, with
Homebrew and starts it at 2 CPU / 4 GB. If you already use Docker Desktop, the
lab uses it instead; give it at least 2 CPUs and 4 GB under Settings →
Resources.

## Install and build the lab

The installer (the first command) puts `labctl` in `~/.local/bin`, then
downloads the lab to `~/snowopslabs` (a git clone of the latest release) and
records it, so `labctl` works from any directory. It needs `git`, which comes with Apple's
Command Line Tools; if they are missing, it tells you to run
`xcode-select --install`.
If `~/.local/bin` is not on your `PATH`, the installer prints one command that
adds it to `~/.zshrc` (or `~/.bash_profile` on bash), creating that file for
you if it is missing - paste it as it is, then open a new terminal.
It also builds `~/Applications/SnowOps Lab Link.app`, so a
`snowops://start/<incident>` link on a web page opens that incident in your lab, in a
new Terminal window, after you press Enter. See
[`open-link`](../reference/cli/lifecycle.md#open-link) to skip or remove it.

`labctl start` is the one command to run first. It builds a lean lab (the
cluster and ingress, no metrics or Grafana), deploys the app, breaks it and
tells you where to begin. It is safe to re-run. For the full lab with Grafana,
run `labctl start --full` instead. After your first fix, take the
next incidents in order with `labctl path start kubernetes-on-call`
([Using the lab](using-the-lab.md#after-your-first-fix)).

What `labctl start` does first: it installs `kubectl`, `helm`, `k3d`, `colima`, `docker` and
`docker-buildx` with Homebrew (a tool you already have at a new enough version
is left alone), starts colima, creates the cluster and installs the platform.
It finishes with the lab's URLs. Then:

```bash
labctl ui                  # http://localhost:3939
```

### Prefer to clone it yourself?

Clone the latest release wherever you keep projects, then install the
matching `labctl` from it:

```bash
git clone --branch stable https://github.com/snowops-oss/snowopslabs.git
cd snowopslabs
./install.sh
labctl start
```

## Giving colima more memory

Set the size in `.env` in your clone; `labctl start` starts a *stopped* colima
at that size, and never shrinks it:

```bash
LAB_CPUS=4
LAB_MEMORY=8
```

A colima that is already running is never resized for you, because restarting
it stops your other containers. Resize it yourself, then bring the lab back:

```bash
colima stop && colima start --cpu 4 --memory 8
labctl start
```

## After a reboot

colima does not start on its own. Run `labctl start`: it starts colima at the
lab's size, restarts the cluster and waits until everything is Ready, keeping
your apps and scenarios. It also checks that Grafana can query Prometheus and
repairs Grafana if not, so the dashboards have data when it says the lab is up.

## Uninstall

```bash
labctl teardown
labctl hosts remove                  # only if you added hosts entries for an older lab
rm -rf ~/.snowops ~/.local/bin/labctl   # and your clone, when you no longer need it
colima delete --data                 # removes the VM and every image in it
```

`colima delete` without `--data` keeps Docker's images and containers for the
next VM.
