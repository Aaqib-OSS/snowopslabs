# Go API - Minimal HTTP Server

A lightweight HTTP server in Go with health checks, readiness probes, and Prometheus metrics.

## Features

- **Health Check** (`/health`) - Always returns 200 OK
- **Readiness Probe** (`/ready`) - Can simulate failures for testing
- **Prometheus Metrics** (`/metrics`) - HTTP request metrics in Prometheus format
- **Graceful Shutdown** - Handles SIGINT and SIGTERM signals cleanly
- **Environment Variable Configuration** - Customize behavior via env vars
- **Optional Failure Simulation** - Simulate readiness failures for testing

## Quick Start

### Running Locally

```bash
# Install dependencies
go mod download

# Run the server
go run main.go

# Or with flags to simulate readiness failure
go run main.go -failure
```

### Using Docker

```bash
# Build
docker build -t go-api .

# Run
docker run -p 8080:8080 go-api

# Run with readiness failure simulation
docker run -p 8080:8080 -e READINESS_FAILURE=true go-api
```

`--build-arg GOARCH=<arch>` (`amd64` or `arm64`) cross-compiles the binary for
that architecture with Go's own compiler, with no emulation. Left empty, the
binary matches the build host. The `exec-format-error` incident uses it to build
a release for the wrong CPU.

## Configuration

### Environment Variables

- `PORT` - Server port (default: `8080`)
- `READINESS_FAILURE` - Simulate readiness failures (default: `false`)
- `SHUTDOWN_TIMEOUT` - Graceful shutdown timeout (default: `30s`)

Seven behaviour switches exist for faults and scenarios. Each is off by
default, and the app behaves exactly as above until one is set:

- `UPSTREAM_URL` - a dependency `/` and `/ready` call on every request. When
  the call fails or answers 5xx, `/` answers 502 with the error
  (`{"error":"upstream: ..."}`) and logs it. `/ready` reports the result in an
  `upstream` field and stays 200, so a dependency outage does not take every
  replica out of the Service. `/` waits up to 8s for the upstream, under the
  server's 10s write timeout; `/ready` waits up to 1s, under any probe's
  timeout.
- `STARTUP_DELAY_SECONDS` - how long the app waits before it listens, as a
  slow start would. Probes get `connection refused` until then.
- `CPU_WORK_MS` - CPU work `/` does per request, measured in milliseconds of
  an unthrottled core at startup. Under a CPU limit the same work takes longer.

- `DATABASE_URL` - a Postgres connection URL. When set, `/` runs `SELECT 1`
  through a connection pool (3s limit) and adds `"database":"ok"` to its
  answer. When the query fails, `/` answers 500 with the driver's error
  (`{"error":"database: ..."}`) and logs it, including Postgres' own text such
  as `FATAL: sorry, too many clients already (SQLSTATE 53300)`. `/health` and
  `/ready` do not query the database, so a database outage does not take every
  replica out of the Service; `/ready` only reports `"database":"configured"`.
- `DB_POOL_SIZE` - connections each replica opens to the database and keeps
  (default `5`, whole number of 1 or more; the app exits with a message that
  says what to set when it is not). The pool is fixed-size, minimum and
  maximum alike, so the server sees `DB_POOL_SIZE` times the replica count in
  connections. Opening the pool does not wait for Postgres: the app serves
  while the server refuses connections, and the pool retries every 5 seconds.
  `/metrics` reports the pool as `db_client_connection_count{state="used"|"idle"}`
  and `db_client_connection_max`.

- `HEALTH_CHECK_DATABASE` - when `true` and `DATABASE_URL` is set, `/health`
  pings the database (1s limit) and answers 503 with
  `{"status":"unhealthy","check":"database","error":"database: ..."}` while the
  ping fails. Unset or any other value keeps `/health` always 200. `/ready` is
  unchanged.
- `UPSTREAM_RESOLVE` - `once` resolves the host in `UPSTREAM_URL` at startup,
  logs the address chosen, and dials that IP and port for every upstream call
  for the life of the process (the URL and `Host` header stay as written). A
  pod that keeps calling a moved dependency until it restarts is what this
  reproduces. If the lookup fails at startup the app logs it and resolves per
  call. Unset or `per-request` resolves on every call; any other value stops
  the app at startup with a message that says what to set.

The chart sets them with `upstreamURL`, `startupDelaySeconds`, `cpuWorkMs`,
`database.secretName` (a Secret with the key `DATABASE_URL`) and
`database.poolSize`.

`HEALTH_CHECK_DATABASE` and `UPSTREAM_RESOLVE` have no chart value; set them
through the chart's `env` map.

`RESPONSE_CACHE_MB` (chart value `responseCacheMb`, 8 by default) is how
much memory `/` spends keeping its most recent responses, 16 KiB each. Memory
use starts at a few MiB and climbs with the traffic served until it reaches the
cap, which is what lets a memory limit that fits at rest fail under load.

### Command-line Flags

- `-failure` - Enable readiness check failure simulation

## API Endpoints

### Health Check
```bash
curl http://localhost:8080/health
# {"status":"ok"}
```

Always 200 unless `HEALTH_CHECK_DATABASE=true` and the database ping fails.

### Readiness Check
```bash
curl http://localhost:8080/ready
# {"status":"ready"}

# With failure simulation:
curl http://localhost:8080/ready
# HTTP 503
# {"status":"not_ready","reason":"simulated failure"}
```

### Stream
```bash
curl -N "http://localhost:8080/stream?seconds=5"
# data: 1
# ...
# data: 5
```

`/stream` answers `text/event-stream` and writes one `data: <n>` line a second
for `seconds` (default 30, 1 to 900; anything else is a 400), then ends. It
moves the write deadline on every line, so the server's write timeout does not
cut it. It is metered under its own `http_route`.

### Version
`/version` lists what the build supports in `features`: `database`,
`health-database`, `resolve-once` and `stream`. Scripts read it to refuse an
image that is too old.

### Metrics (Prometheus format)
```bash
curl http://localhost:8080/metrics
```

Available metrics:
- `http_server_request_duration_seconds` - Request latency histogram, OpenTelemetry
  semantic conventions. Its `_count` series is the request count: semconv defines
  no separate counter. Labels: `http_request_method`, `http_route`,
  `http_response_status_code`, `app`.

## Graceful Shutdown

The server gracefully handles shutdown signals:
- Listens for SIGINT (Ctrl+C) and SIGTERM
- Provides 30 seconds (configurable) to complete in-flight requests
- Logs shutdown events

## Example: Kubernetes Probes

```yaml
livenessProbe:
  httpGet:
    path: /health
    port: 8080
  initialDelaySeconds: 10
  periodSeconds: 5

readinessProbe:
  httpGet:
    path: /ready
    port: 8080
  initialDelaySeconds: 10
  periodSeconds: 5
```
