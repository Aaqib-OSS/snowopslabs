# Server, metrics & auth

## `labctl ui`

Serves the web dashboard and the REST API, and opens a browser.

On WSL2, where no Linux desktop is present, `ui` opens the URL in the host
Windows browser by trying openers in order: `wslview` (wslu),
`powershell.exe -NoProfile -Command Start-Process`, `cmd.exe /c start ""`, and
finally `xdg-open`. See
[Getting started on Windows (WSL2)](../../getting-started/wsl.md#opening-the-lab-from-windows).

```bash
labctl ui                             # http://127.0.0.1:3939
labctl ui --port 8080
labctl ui --ui-dir src/ui/dist        # serve the UI live from disk during development
```

| Flag | Default | Description |
|---|---|---|
| `--port` | `3939` | port to serve on |
| `--bind` | `127.0.0.1` | address to bind. `0.0.0.0` exposes it on the network and requires auth |
| `--ui-dir` | `$LABCTL_UI_DIR` | serve the UI from this directory instead of the embedded bundle |
| `--tls-cert` | - | TLS certificate (PEM); enables HTTPS when set with `--tls-key` |
| `--tls-key` | - | TLS private key (PEM) |
| `--tls-self-signed` | `false` | serve HTTPS with a self-signed certificate for this machine's host name and addresses. It is made once, kept in `~/.snowops/state/<cluster>/tls/`, and replaced when it would expire within a week or no longer covers an address. Cannot be combined with `--tls-cert` |

`labctl ui kubeconfig [--address <ip>]` writes the lab's admin kubeconfig for
another machine to stdout, for an operator; see [Running a shared team server](#running-a-shared-team-server).

The server refuses a network-exposed bind while authentication is off, because
that would put cluster-control endpoints on the network. On a network bind it
prints the address of every interface other machines can reach, and warns when
it serves plain HTTP.

The dashboard shows cluster status, platform component health, applications
with deploy and destroy actions, scenarios with activate and deactivate
controls, and live updates over WebSocket. The UI is built into the binary by
`make cli-build`; during development, `make ui-dev` serves it from disk with no
Go rebuild.

## The API

Everything the UI does is available under **`/api/v2`** - the only API surface.
There is no unversioned `/api`; a request there gets the SPA shell, not JSON
([ADR-0013](../../adr/0013-remove-unversioned-api.md)).

Conventions, from [ADR-0006](../../adr/0006-api-conventions.md):

- **Errors are `application/problem+json`.** Branch on the `type` slug, never on
  the message. The human-readable cause is in `detail`. A path under `/api/v2`
  that no route serves answers `404` with `not_found`, and a route called with a
  method it does not accept answers `405` with `method_not_allowed`; neither
  gets the SPA shell. A route that names an app, scenario, service, runtime,
  challenge or learning path that does not exist answers `404 not_found`
  before it accepts any work, and no `detail` repeats a path on the server's
  disk.
- **Request bodies are JSON of at most 1 MiB.** A larger one answers
  `413 request_too_large`, and a body that is not valid JSON answers
  `400 invalid_request`; neither starts any work. A route whose body is
  optional, such as `scenarios/{name}/up`, accepts an empty one.
- **List collections are paginated**: `{items, nextCursor}`, with `?limit` (max
  200) and an opaque `?cursor`. Page until `nextCursor` comes back empty.
- **Catalog reads carry an `ETag`** and honour `If-None-Match` (→ 304).
- **Every request carries `X-Request-ID`**, echoed back and present on every log
  line - a sane inbound value is honoured, otherwise one is minted.
- **Events stream** over WebSocket at `/api/v2/ws`, with an SSE fallback at
  `/api/v2/stream`. Both are cursor-based: pass `?after=<seq>` to resume without
  a gap.

```bash
curl -s localhost:3939/api/v2/scenarios | jq '.items[].name'
curl -s 'localhost:3939/api/v2/runs?limit=10' | jq '.nextCursor'
```

## Metrics

An optional Prometheus endpoint, **off by default**:

```bash
LABCTL_METRICS=true labctl ui --port 3939
curl http://localhost:3939/metrics
```

When unset it adds no scrape surface at all. When enabled it serves the standard
text format with no auth, so a local Prometheus can scrape it.

| Metric | Type | Labels | Meaning |
|---|---|---|---|
| `labctl_http_requests_total` | counter | `method`, `route`, `status` | API requests handled; `route` is the path template, e.g. `/api/v2/apps/{name}/build` |
| `labctl_http_request_duration_seconds` | histogram | `method`, `route` | API request latency |
| `labctl_runs_total` | counter | `kind`, `status` | run-engine runs by kind and terminal outcome |
| `labctl_run_duration_seconds` | histogram | `kind` | run-engine execution time |
| `labctl_runs_in_flight` | gauge | - | runs currently executing |
| `labctl_build_info` | gauge | `version` | always 1; carries the build version |

Metrics and access logs are installed as middleware around the whole mux, so a
new route cannot ship unmeasured.

## `labctl users`: team mode

Accounts for the API and UI. Authentication is **off by default**; the server
enforces it only when started with `LABCTL_AUTH=true`. These commands edit
`~/.snowops/state/<cluster>/users.yaml` (Argon2id hashes, mode 0600) either way. Older
PBKDF2-HMAC-SHA256 hashes still verify, so an existing file keeps working.

Two roles: `operator` (full control) and `participant` (run challenges,
scenarios and learning paths, work an incident: check its status and reveal
hints; read status). A participant cannot change the platform, runtime, lab,
apps, services or traffic, and cannot inject an incident or end one with the
escape hatch: the lab runs one incident for the whole team, so starting and
ending it is the operator's. One read is the operator's too:
`GET /api/v2/incidents/round`, the facilitator's view of the round, which names
a silent fault and lists who ran each check.

```bash
labctl users add <name> --role operator --password '<password>'
labctl users add <name> --role participant                         # prompts for the password
LABCTL_PASSWORD='<password>' labctl users add <name> --role participant # scripted
labctl users list                                                  # names and roles, never hashes
labctl users kubeconfig <name> > <name>.kubeconfig                 # a participant's own cluster access
labctl users remove <name>
```

Password precedence for `users add`: `--password`, then `LABCTL_PASSWORD`, then
an stdin prompt.

### `labctl users kubeconfig`

Writes a kubeconfig for one participant to stdout. It holds a token for a
ServiceAccount of their own, `participant-<name>` in the `lab-participants`
namespace, so a cluster that keeps an audit log names the person. It works for a
k3d lab only, as `labctl ui kubeconfig` does.

| Flag | Default | Description |
|---|---|---|
| `--address` | the first address `labctl ui` prints | this machine's address that participants reach the cluster on |
| `--duration` | `12h` | how long the token works, at least `10m`. Running the command again issues another |

The user name must be one Kubernetes accepts: lower-case letters, digits, `-`
and `.`. The rules are in
[`platform/_rbac/participant.yaml`](../../../platform/_rbac/participant.yaml):

| Where | A participant can |
|---|---|
| The namespace of each deployed app | change what an app is made of: workloads, Services, ConfigMaps, Secrets, NetworkPolicies, RBAC, certificates; run commands in its pods |
| A namespace an incident is fixed in | the same, for as long as the incident is active. In the `postgres` namespace, only run commands and read the app's credentials |
| `monitoring` | port-forward |
| A namespace that is being deleted | change the `MockService` left in it, for `namespace-stuck-terminating`: a namespace being deleted loses its own access rules first, so this one holds in every namespace |
| Everywhere else | read nodes, pods, logs, events, workloads and networking, but no Secret, ConfigMap or PrometheusRule |

A fault's record is a ConfigMap in `kube-system` and its alert is a
PrometheusRule, so a participant can read neither. Access is given in the
namespaces that exist when the command runs: deploy the apps and write the
kubeconfigs before you inject, and run the command for any one participant again
after deploying another app.

`labctl users remove` deletes the ServiceAccount. Its tokens stop working within
about ten seconds, the time the API server remembers a token it has accepted.
If the cluster does not answer, it prints the command that does it later.

Enable auth:

```bash
LABCTL_AUTH=true labctl ui --port 3939
```

The UI then shows a login screen, and the API requires a session cookie or
`Authorization: Bearer <token>` from `POST /api/v2/auth/login`. Participants get
**403** on operator-only mutations, and scored runs are attributed to the
authenticated user.

Sessions last 12 hours and are kept in the lab database
(`~/.snowops/snowops.db`), so restarting `labctl ui` keeps everyone logged in;
logging out ends the session on the server. The database holds a SHA-256 hash
of each session token, never the token, so a copy of it cannot be used to log
in. Each request is checked against `users.yaml`, which the server reads again
when it changes (it looks at most once a second), so `labctl users add` and
`labctl users remove` apply without a restart: a session whose user was removed
is refused, and a user whose role changed gets the new role. `labctl users
remove` also deletes that user's sessions from the database. A `users.yaml`
that stops parsing leaves the server with the users it had, and it logs a
warning. If the database cannot be opened, the server logs a warning at startup
and every login fails until it can.

> OIDC and SSO are out of scope. Serve behind TLS for anything beyond localhost - the
> cookie is `HttpOnly` and `SameSite=Strict`, and `Secure` only when the request
> arrived over TLS. See the
> [security posture](../../architecture/ARCHITECTURE.md#security-posture) for
> what is and is not implemented.

## Running a shared team server

One machine runs the lab and serves it to everyone: the web UI and API over
HTTPS with logins, and the cluster's API for `kubectl`. It is the setup a
[game day](../../game-day.md) uses. It serves **one team on one cluster**:
everyone shares the lab, one incident runs at a time, and nothing is isolated
between users. In the UI a participant can read everything an operator can,
except the Facilitator page, which follows a game day round. In
the cluster each participant has an account of their own that can change the
apps and not the platform. Two teams that compete need a lab each.

SnowOps Labs ships no container image or Helm chart for `labctl` itself; the
`incluster` [runtime profile](../../runtime-profiles.md) points the lab at a
cluster you already have, but `labctl` still runs on a machine, as here.

**1. Add the people.** Run on the lab machine: one `operator` account for
the facilitator, and one `participant` account per person, each under the
name they will log in with. Each command asks for the password; share it with
that person out of band.

```bash
labctl users add <facilitator> --role operator
labctl users add <participant> --role participant   # once per participant
labctl users list
```

Use lower-case letters, digits, `-` and `.` in a participant's name, which their
cluster account takes too (step 3).

A running server picks up `users.yaml` changes within a second, so people can
be added or removed while it runs. Sessions survive a restart.

**2. Start the server** with auth on, bound to the network, with HTTPS:

```bash
LABCTL_AUTH=true labctl ui --bind 0.0.0.0 --tls-self-signed
```

It prints a URL for each of the machine's addresses and the certificate's
SHA-256 fingerprint:

```
Starting labctl web UI at https://192.0.2.10:3939
  also at https://localhost:3939
HTTPS uses a self-signed certificate (~/.snowops/state/<cluster>/tls/server.crt), valid until 2027-02-05.
Browsers warn the first time; accept only if the certificate's SHA-256 fingerprint is:
  5C:1E:...:9A
```

`192.0.2.10` stands for the lab machine's address on your network; the first
URL is the one to send.

Send people the first URL and the fingerprint. Their browser warns about the
certificate once; they compare the fingerprint in the certificate details and
accept. To skip the warning, serve a certificate your team already trusts with
`--tls-cert` and `--tls-key` instead. Keep the terminal open, or run the
command under `tmux` or `nohup`: the server stops when it exits.

**3. Give people `kubectl`.** The k3d cluster's API listens on every interface
of the lab machine, but its certificate does not name the machine's address,
so the kubeconfig names the address and checks the certificate against
`kubernetes`, a name it does carry. With the apps deployed, write one file per
participant. Give it the address in the first URL `labctl ui` printed, or leave
`--address` out to use that address:

```bash
labctl users kubeconfig <participant> --address <lab machine address> > <participant>.kubeconfig
kubectl --kubeconfig <participant>.kubeconfig get nodes
```

The command checks that the cluster's API answers at the address before it
prints anything, and stops with an error when the cluster is not running or
the address is not one of the machine's. It reads the lab's own kubeconfig
and works for a k3d lab only.

Send each person their own file, the way you send their password: whoever has it
acts as them. They run `export KUBECONFIG=$PWD/<participant>.kubeconfig`.
[`labctl users kubeconfig`](#labctl-users-kubeconfig) lists what it can reach.
The token stops working after 12 hours; `--duration` changes that.

An operator on another machine uses `labctl ui kubeconfig` instead, with the same
`--address`. That file holds the cluster's admin credentials, so do not give it
to participants.

**4. Dashboards.** Lab hostnames end in `.localhost` by default, which every
browser resolves to its own machine, so `grafana.<cluster>.localhost` works
only on the lab machine. To serve them on names that resolve on the network,
set `DOMAIN_SUFFIX` in the lab's `.env` to a name under `sslip.io` that carries
the lab machine's address, then run `labctl start`:

```bash
echo 'DOMAIN_SUFFIX=snowops.192.0.2.10.sslip.io' >> .env
labctl start
```

`sslip.io` is a public DNS service that answers `grafana.snowops.192.0.2.10.sslip.io`
with `192.0.2.10`, so participants need no hosts-file entries; `nip.io` works
the same way. Both k3d and kind publish the ingress on every interface of the
lab machine. `labctl start` moves a lab that already runs to the new names in
place, and from then on the UI's dashboard links, scenario Explore pages and
the links in Prometheus and Alertmanager alerts use them. Grafana's own links
(share links, for example) follow after `labctl platform up monitoring/grafana`
on a lab that existed before. The dashboards' Ingresses name the `traefik`
class, so this needs the default `INGRESS_PROVIDER=traefik`.

Some routers and company DNS servers refuse public answers that point at
private addresses, so `sslip.io` names do not resolve there. On such a network,
run `labctl hosts add` on the lab machine: it maps the names to the address
they carry and prints the same line for participants to add to their own hosts
file.

Anyone who can reach the lab machine can then open every lab hostname, not
only the dashboards. Grafana keeps its default `admin` / `admin` login unless
you set `GRAFANA_ADMIN_PASSWORD` before installing it, Vault's dev server takes
the root token `root` unless you set `VAULT_DEV_ROOT_TOKEN` before installing
it, and the Chaos Mesh dashboard asks for no login and can start experiments.
Use it on a network you trust.

Without that, participants reach Grafana and Prometheus with `kubectl
port-forward`:

```bash
kubectl -n monitoring port-forward svc/grafana 3000:80
kubectl -n monitoring port-forward svc/prometheus-kube-prometheus-prometheus 9090:9090
kubectl -n monitoring port-forward svc/prometheus-kube-prometheus-alertmanager 9093:9093
```

Then open `http://localhost:3000` (Grafana, `admin` / `admin`),
`http://localhost:9090` (Prometheus) and `http://localhost:9093`
(Alertmanager). These are the names with the default `METRICS_PROVIDER`;
`kubectl -n monitoring get svc` lists them for another.

**5. Check it.** Each person opens the URL, checks the fingerprint, and logs
in; the sidebar shows their name and role. From a terminal, with the
certificate copied from `~/.snowops/state/<cluster>/tls/server.crt` on the lab
machine so `curl` verifies it:

```bash
curl -s --cacert server.crt -c cookies -H 'Content-Type: application/json' \
  -d '{"username":"<name>","password":"<password>"}' https://<lab machine address>:3939/api/v2/auth/login
curl -s --cacert server.crt -b cookies https://<lab machine address>:3939/api/v2/auth/me
```

`auth/me` answers `{"authEnabled":true,"authenticated":true,"user":"<name>","role":"participant"}`.

**Stopping.** Ctrl-C stops the server. `labctl users remove <name>` ends a
person's access to the UI on their next request, and their kubeconfig within
seconds.
