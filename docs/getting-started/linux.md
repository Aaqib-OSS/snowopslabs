# Getting started on Linux

Works on amd64 and arm64 with any distro that runs Docker Engine. On Ubuntu,
Debian, Fedora, the RHEL family, Amazon Linux, Arch and Alpine, `labctl start`
installs Docker for you. In a terminal, run:

```bash
curl -fsSL https://labs.snowops.net/install.sh | sh
labctl start
```

With Homebrew, `brew install snowops-oss/tap/snowopslabs` installs labctl instead of
the first command.

The rest of this page says what you need and what these two commands do.

## What you need

- **Docker Engine.** `labctl start` installs it from Docker's repository for your
  distro if it is missing (this is the one step that uses sudo).
- **2 CPUs and 4 GB of free memory.** Docker runs on your machine directly, so
  the lab uses the host's memory; close memory-hungry programs if you are
  short ([Resources](../resources.md)).
- **About 10 GB of free disk.**
- **git** (`sudo apt install git` or your distro's equivalent).

## Install and build the lab

The installer (the first command) puts `labctl` in `~/.local/bin`, then
downloads the lab to `~/snowopslabs` (a git clone of the latest release) and
records it, so `labctl` works from any directory. It needs no sudo.

`labctl start` is the one command to run first. It builds a lean lab (the
cluster and ingress, no metrics or Grafana), deploys the app, breaks it and
tells you where to begin. It is safe to re-run. For the full lab with Grafana,
run `labctl start --full` instead. After your first fix, take the
next incidents in order with `labctl path start kubernetes-on-call`
([Using the lab](using-the-lab.md#after-your-first-fix)).

On a desktop the installer also registers `labctl` for
`snowops://start/<incident>` links, so a link on a web page opens that incident in
your lab, in your terminal, after you press Enter. See
[`open-link`](../reference/cli/lifecycle.md#open-link) to skip or remove it.

`labctl start` downloads `kubectl`, `helm` and `k3d` into `~/.local/bin` (no sudo; a
tool you already have at a new enough version is left alone) and prints the
line to add to your shell profile if that directory is not on your `PATH`.

### Prefer to clone it yourself?

Clone the latest release wherever you keep projects, then install the
matching `labctl`:

```bash
git clone --branch stable https://github.com/snowops-oss/snowopslabs.git
cd snowopslabs
./install.sh
labctl start
```

### The docker group

If `labctl start` installs Docker, it adds you to the `docker` group so you can use it
without sudo. Group membership only applies to new login sessions, so `labctl start`
stops and asks you to log out and back in (or run `newgrp docker`), then run
`labctl start` again. The same message appears if Docker refuses you for this
reason later.

### Rootless Docker

Rootless Docker cannot bind ports below 1024, so the lab's ingress moves to
8080/8443. Every URL labctl prints, and every check, follows it.

### inotify limits

The lab raises `fs.inotify.max_user_instances` to 512 so log shippers can run.
On Linux the cluster's nodes share your kernel, so this changes the setting for
your whole machine until the next reboot.

## After a reboot

Docker usually starts on boot. Run `labctl start` to restart the cluster in
order and wait until it is healthy; your apps and scenarios are kept.

## Uninstall

```bash
labctl teardown
labctl hosts remove                  # only if you added hosts entries for an older lab
rm -rf ~/.snowops ~/.local/bin/labctl   # and your clone, when you no longer need it
```
