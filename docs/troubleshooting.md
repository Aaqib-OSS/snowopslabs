# Troubleshooting

labctl's errors say what went wrong and print the command that fixes it. This
page collects them by symptom. `labctl doctor` checks your machine, and
`labctl status` checks the lab.

## Installing and building the lab

| Symptom | Cause and fix |
|---|---|
| `labctl: command not found` after installing | `~/.local/bin` is not on your `PATH`. The installer prints one command that adds it to the right startup file (`~/.zshrc`, `~/.bash_profile` or `~/.bashrc`); paste it as it is, or add `export PATH="$HOME/.local/bin:$PATH"` to that file yourself and open a new terminal. |
| `No lab found on this machine. Download it to ~/snowopslabs now?` | `labctl start` found no lab. Press Enter to download it (`labctl get`), then `start` carries on. Without a terminal, or to skip the question, run `labctl start --yes`. |
| `could not find your lab` | labctl does not know where your lab is. Run `labctl get` to download it to `~/snowopslabs`, or record a folder that already holds one with `labctl get --dir <folder>`. With your own clone, run `./install.sh` in it once (`make cli-install` does the same for a source build), `cd` into it, or set `SNOWOPS_LAB_DIR`. |
| `git is not installed, and labctl needs it to download the lab` (or `install.sh`: `git is needed to download the lab`) | Install git with the command printed (`xcode-select --install` on macOS, `sudo apt install git` on Ubuntu and WSL), then run the same command again. |
| `… already exists and is not a lab` | `labctl get` will not clone into a folder that holds other files. Move that folder away, or choose another with `labctl get --dir <folder>`. |
| `install.sh`: `could not read the latest release` | The installer could not look up the latest release on GitHub (a proxy can hide the redirect it reads). Name the release instead: `curl -fsSL https://labs.snowops.net/install.sh \| SNOWOPS_VERSION=X.Y.Z sh`. |
| A `snowops://` link does nothing, or the browser says no app opens it | The handler is not registered. Run `./install.sh` in your clone again and read its last lines: it says when it skipped the link (WSL, or Linux with no desktop) and why. On WSL, run the command the page shows instead. |
| `… is not a lab link` | The link is not `snowops://start/<fault>`. labctl runs nothing from it. Start the fault with `labctl start <fault>` instead. |
| `the lab recorded in ~/.snowops/lab-dir … is gone` | You moved or deleted your clone. Run `./install.sh` in its new place. |
| `labctl is X but the lab in … is Y. Bring the lab up to X` | labctl was upgraded (for example with `brew upgrade snowopslabs`) and the lab was not. Run `labctl get --upgrade`. |
| `labctl is X but the lab in … is Y. Upgrade labctl to match it` | Your clone moved to a newer release (for example after `git merge origin/stable`). Run the command it prints: `brew upgrade snowopslabs` for a Homebrew install, `./install.sh` in the clone otherwise. |
| `this labctl is a development build of commit X, but the lab in … is at commit Y` | You built `labctl` from source and the clone has moved on. Run `make cli-install` in the clone. |
| `this labctl is a development build, so it cannot be checked against the lab` | The build carries no commit (it was built outside a git checkout), so `labctl` cannot compare it with the clone. Run `make cli-install` in the clone. |
| `… is development content` | You cloned `main`. Clone `--branch stable`, or `git switch stable`, then `./install.sh`. |
| `install.sh`: `this checkout is development content` | Same: switch to `stable`, or build labctl from source (CONTRIBUTING). |
| `kubectl has no context "k3d-<name>", so labctl cannot find this lab's cluster` | The lab was made before labctl kept its own kubeconfig, and your kubeconfig no longer has its context (`kubectl config get-contexts`). Run `labctl start`; it keeps your apps and scenarios where the cluster still exists. |
| `lab state is in both … and …` | An older labctl kept state inside the clone (`.labctl/`). labctl now uses `~/.snowops/state/<cluster>/`; copy what you need from `.labctl/`, then delete it. |
| `docker is too small for the lab` | Docker has less than 2 CPU / 4 GB. Resize it with the printed command (colima, Docker Desktop, `.wslconfig` or native Linux), then `labctl start`. |
| `the Docker daemon is not running` | Start it with the printed command. On macOS with colima, `labctl start` starts it for you. |
| `the Docker daemon refused this user` | You were just added to the `docker` group. Log out and back in (WSL: `wsl --shutdown` in PowerShell), then `labctl start`. |
| `this WSL distro has Docker Desktop integration turned off` | Docker Desktop → Settings → Resources → WSL Integration → enable your distro. |
| `could not download <image>` | A registry download stalled twice. Check your connection, proxy or VPN, then `labctl start` again; it resumes. |
| `REGISTRY_MIRRORS entry '<x>' is not valid` | An entry is not `<registry>=<mirror>`, repeats a registry, or has a scheme other than `http://` or `https://`. Fix it in `.env`, then `labctl start`. [Registry mirrors](runtime-profiles.md#registry-mirrors) has the format. |
| `the platform did not install cleanly` | Usually Docker is short of memory (`TLS handshake timeout`, pods Pending). `labctl doctor`, then `labctl start`. Installs are safe to repeat. |
| `setup-tools`: a tool `is older than` its minimum after installing | An older copy earlier on your `PATH` shadows the new one. Remove it, or put `~/.local/bin` (Homebrew's directory on macOS) earlier on `PATH`. |

## Using the lab

| Symptom | Cause and fix |
|---|---|
| The dashboard or `labctl status` says the cluster is **unreachable** | Docker or colima is stopped, usually after a reboot, or out of memory. Run `labctl start`; it keeps your apps and scenarios. |
| `labctl status` or `labctl doctor` says your current kubectl context is another cluster | Harmless to labctl: it runs only against the lab's own kubeconfig (`~/.snowops/state/<cluster>/kubeconfig`), never your current context. Plain `kubectl` still uses your context; `kubectl config use-context <lab context>` points it at the lab. |
| `labctl lab status --live` says `unreachable (…)` with `has no cluster named`, `has no kubeconfig`, `cannot list clusters`, `did not answer within 20s` or `is not answering` | That sentence comes from the runtime's `status.sh` and names the cause. No cluster or no kubeconfig: run `labctl start`. Cannot list clusters, did not answer or not answering: Docker is usually stopped, busy or out of memory; `labctl doctor`, then `labctl start`. On `incluster`, check the API server and the pod's ServiceAccount instead. |
| `Not enough memory for <scenario>` | Run the commands it prints: `labctl scenario down` for a scenario, `labctl platform down` for components only it used or nothing uses. Or resize Docker as printed. [Resources](resources.md) lists what each scenario needs. |
| `platform prerequisite(s) not installed`, `required app(s) not deployed` or `scenario <name> needs what this lab does not have yet` | Run `labctl scenario up <name>` in a terminal and answer `y`, or add `--yes` in a script. |
| `incident inject` says `scenario "<name>" must be active` | The fault breaks something that scenario sets up. Run `labctl scenario up <name>` first, then inject again. |
| `incident inject` says the app `does not use a database`, `does not call an upstream`, `does not support a database health check` or `cannot resolve its upstream once` | The fault needs a go-api build newer than the one deployed (`/version` lists what a build supports under `features`). Rebuild and redeploy it with `labctl app build go-api && labctl app deploy go-api`, then inject again. Nothing was changed. |
| `incident inject` fails or times out, and the app still looks changed | The fault script stopped part way and no incident was recorded. `labctl incident resolve <name>` puts the lab back; the error names the command. |
| A list warns `... already provided by <dir> - skipped`, or `labctl validate` reports `already provided by` | An item in a `SNOWOPS_CONTENT_PATH` root has the same name as one in the repository or an earlier root, so only the first loads. Rename the directory and its `name:`. |
| An app pod is in `ImagePullBackOff` | Its image was not built into the cluster. `labctl app build <name>`, or use `--deploy-prereqs`. |
| URLs end in `:8080` | Something else holds port 80, so the ingress moved to 8080. Every URL and check follows it. To get 80 back, free it and `labctl reset --rebuild`. |
| Grafana dashboards show No data: a warning on the App picker, an empty Namespace picker, or `Unable to find datasource plugin` / `Plugin not registered` | Grafana cannot query Prometheus. Run `labctl start`: it checks that Grafana can query Prometheus and re-applies Grafana when it cannot (`labctl platform up monitoring/grafana` does the same by hand). If init still reports `grafana still cannot query Prometheus`, check the Prometheus pod runs: `kubectl -n monitoring get pods`. If you changed Grafana's admin password, set `GRAFANA_ADMIN_PASSWORD` in `.env` so init can run the check. |
| A node stays `NotReady` after a restart | `labctl start` restarts the cluster and corrects the address Kubernetes records for any node whose container came back with a different IP (the server included), keeping its pods. If it still fails, `labctl reset --rebuild` rebuilds the lab from scratch. When `labctl status` names a node whose k3s logged `too many open files`, run the commands it prints. |
| `<scenario> needs 2 agent nodes` on kind | kind cannot add nodes to a running cluster. Set `AGENTS=2` in `.env` and `labctl reset --rebuild`. |
| `the cluster is up, but it has no network plugin` | The lab was built with `CNI_PROVIDER=none`. Install a plugin yourself, or run `labctl platform up network/cilium`, then `labctl start` again. |
| `<scenario>` needs Cilium, and installing it says the cluster already has a network plugin | The plugin is chosen when the cluster is built. Set `PROFILE=kind` and `CNI_PROVIDER=cilium` in `.env` and `labctl reset --rebuild`. |
| `<scenario> must run on its own` | Bring down the other active scenarios first. |
| A lab URL shows another page, an empty reply, or nothing | Another lab or program on this machine (another user's Docker VM, for one) answers on the lab's port. `labctl start` checks this and moves a k3d lab to a free port; on kind, free the port or set `HTTP_PORT` / `HTTPS_PORT` and `labctl reset --rebuild`. |
| A check says Prometheus or Grafana returned 404 | Another service on the lab's port answered instead of the lab. Re-run `labctl start`; it confirms the lab answers and moves it if not. |
| URLs end in `.k3d.local`, need `/etc/hosts` entries, or take 5 seconds to open on a Mac | The lab was built before URLs moved to `*.localhost` (macOS sends `.local` lookups to Bonjour, which is slow). Run `labctl start`: it moves the lab to `*.localhost` names in place, keeping your apps and scenarios, and those names need nothing. Then `labctl hosts remove` drops the old `/etc/hosts` entries. To keep the old names, set `DOMAIN_SUFFIX=k3d.local` in `.env`. |
| `labctl start` still prints `.k3d.local` URLs after you updated the clone | The `labctl` on your `PATH` is an older one, usually the release `install.sh` put in `~/.local/bin`, while `make cli-build` writes `./bin/labctl`. Run `./bin/labctl start`, or `make cli-install` to replace the installed one (`command -v labctl` shows which runs). A `labctl ui` started before the move shows the old URLs until you restart it. |
| `a kind cluster named 'snowops' already exists` (or k3d) | Lab names are unique per machine, because URLs and lab state are keyed by them. Set `CLUSTER_NAME` in `.env` to another name. |
| A pod you just started resolves names or connects where a NetworkPolicy should block it | On k3s the policy controller starts enforcing on a new pod a moment after it starts, so a test in its first second gets through. Wait a few seconds first: `kubectl run … -- sh -c 'sleep 5; nslookup <name>'`. |
| With `LABCTL_AUTH=true`, every login answers `internal_error` and the server log says `auth enabled but the lab database did not open` | Sessions are kept in `~/.snowops/snowops.db`, and the server could not open it. The `run store unavailable` line above it in the log says why: most often the database was written by a newer `labctl` (upgrade this one) or the directory is not writable. Fix that and restart `labctl ui`. |

## AI assistant (MCP)

| Symptom | Cause and fix |
|---|---|
| The assistant says it cannot start `labctl`, or `spawn labctl ENOENT` | A desktop app does not see your terminal's `PATH`. Run `command -v labctl` in a terminal and put the full path it prints in the configuration, in place of `labctl`. |
| `unknown command "mcp" for "labctl"` | This labctl is older than 1.16. Upgrade it: `brew upgrade snowopslabs`, or run the install command again. |
| The assistant says the lab is still being built | A first lab takes 5 to 10 minutes. Keep the assistant open and ask it to check again. If you closed it, the build stopped: run `labctl start`, or ask it to start the incident again. It carries on from where it was. |
| `the lab build stopped before the incident was ready` | The lines after it are labctl's own error, with the command that fixes it. Run that in a terminal, then ask the assistant to start the incident again. |
| The assistant fixed the incident itself | It used its own shell, not this server. Tell it to coach and not to change the cluster, then start another incident. |

## Windows (WSL2)

For a complete troubleshooting guide organized by symptom (covering browser
launching, DNS resolution (`*.localhost` vs `DOMAIN_SUFFIX=127.0.0.1.nip.io`),
`/etc/wsl.conf` (`generateHosts`, `systemd`, `interop`), Docker Desktop WSL
integration, line endings, and idle cluster recovery) see the
[WSL2 Troubleshooting guide](getting-started/wsl.md#troubleshooting).

## GitHub Codespaces

A setup that failed before installing labctl, Docker still starting during setup, and
`*.localhost` links that do not open in your browser are covered in
[Running the lab in GitHub Codespaces](getting-started/codespaces.md#when-something-goes-wrong).

## Recovering a stuck run

labctl records every operation as a run and holds a lock per lab resource while it works, so two operations cannot change the same thing at once. These messages appear when a run ended without releasing its lock, usually because labctl or the machine stopped mid-operation. `labctl runs list` shows the runs, and `labctl runs logs <run-id>` shows what each one did.

| Symptom | Cause and fix |
|---|---|
| `Recovery required` or a held key after labctl exited | Read `labctl runs logs <run-id>` and check the lab. Work or a child process may still be running. `labctl runs recover <run-id>` previews the override; add `--force` only when you intend to permit another operation on the same key. Ordinary cancellation does not release this key. |
| Recovery says an owner lock is busy | The owner may still be executing. Let it finish or stop it, then inspect the lab before retrying recovery. `--force` does not bypass a live owner. |
| `owner registration raced cleanup` | Retry the labctl command. Another engine repeatedly removed its unused registration file before it could take the lock. No work was accepted by that engine. |
| `could not clean unused owner files; inspect the owner directory` | Engine startup continues and other eligible files are still cleaned. Inspect the named unused entries in `<database>.owners` for invalid types or permissions. Do not change referenced or locked owner files. |
| Recovery reason is `owner_missing` | Startup continues, cancels that owner's queued work, and keeps running work's key and logs with recovery required. A missing file does not prove the work stopped. Check the lab, preview `labctl runs recover <run-id>`, then add `--force` only to permit new work on that key. The stronger warning and release audit retain the missing-owner uncertainty. Do not delete `<database>.owners` or recreate a referenced file. |
| Recovery cannot check an owner file for another reason | Keep the key reserved and repair the owner-file problem. `--force` does not bypass other probe errors. Do not create, replace or delete referenced files to bypass the check. Use the canonical database and owner directory on local storage. |
| Migration requires an offline store | Stop every labctl server, CLI and worker, back up the database, upgrade all entry points, then retry. Old binaries without upgrade locks must also be stopped; the new lock cannot detect them. |
| `Key released by operator` | The recorded actor explicitly released the key. The operation may still be running. Read the release audit and check the lab before starting replacement work. |
| `Could not remove traffic job`, `configmap` or `namespace` after cancelling start | The cleanup request failed. When the cluster responds, inspect the saved run with `labctl runs logs <id>` and run `labctl traffic stop`. Cleanup preserves a namespace or ConfigMap that existed before start. |

## Still stuck

`labctl runs list` shows every operation labctl ran and `labctl runs logs <id>`
its full output. Open an [issue](https://github.com/snowops-oss/snowopslabs/issues)
with the output of `labctl doctor` and `labctl status`.
