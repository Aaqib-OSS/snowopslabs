package main

import (
	"context"
	"fmt"
	"net"
	"net/http"
	"net/url"
	"strconv"
	"time"
)

// features lists what this build supports, for /version. Scripts read it to
// refuse an image that is too old for what they need.
var features = []string{"database", "health-database", "resolve-once", "stream"}

// healthDBTimeout bounds the database ping "/health" makes when
// HEALTH_CHECK_DATABASE is on, so a hung database fails the probe quickly.
var healthDBTimeout = time.Second

// healthCheckDatabase makes "/health" fail while the database does not answer.
var healthCheckDatabase = getEnv("HEALTH_CHECK_DATABASE", "") == "true"

// checkHealthDatabase pings the database when the check is on and one is
// configured. It returns nil otherwise.
func checkHealthDatabase(ctx context.Context) error {
	if !healthCheckDatabase || db == nil {
		return nil
	}
	ctx, cancel := context.WithTimeout(ctx, healthDBTimeout)
	defer cancel()
	return db.ping(ctx)
}

// Values of UPSTREAM_RESOLVE.
const (
	resolvePerRequest = "per-request"
	resolveOnce       = "once"
)

// parseUpstreamResolve reads UPSTREAM_RESOLVE. An empty value is per-request.
func parseUpstreamResolve(raw string) (string, error) {
	switch raw {
	case "", resolvePerRequest:
		return resolvePerRequest, nil
	case resolveOnce:
		return resolveOnce, nil
	}
	return "", fmt.Errorf("UPSTREAM_RESOLVE=%q is not a mode: set it to %q, or leave it unset to resolve on every call", raw, resolveOnce)
}

// lookupHost resolves a name to addresses. Tests replace it.
var lookupHost = net.DefaultResolver.LookupHost

// upstreamHostPort returns the host:port a call to rawURL dials.
func upstreamHostPort(rawURL string) (host, port string, err error) {
	u, err := url.Parse(rawURL)
	if err != nil || u.Hostname() == "" {
		return "", "", fmt.Errorf("UPSTREAM_URL=%q has no host: set it to a URL such as http://dependency:8080", rawURL)
	}
	port = u.Port()
	if port == "" {
		port = "80"
		if u.Scheme == "https" {
			port = "443"
		}
	}
	return u.Hostname(), port, nil
}

// resolveUpstreamOnce resolves the host in rawURL and returns the IP:port every
// call should dial. It returns "" when the host cannot be resolved, which
// leaves the app resolving on each call.
func resolveUpstreamOnce(ctx context.Context, rawURL string) string {
	host, port, err := upstreamHostPort(rawURL)
	if err != nil {
		logger.Warn("upstream not pinned, resolving per request", "error", err)
		return ""
	}
	ctx, cancel := context.WithTimeout(ctx, 5*time.Second)
	defer cancel()
	addrs, err := lookupHost(ctx, host)
	if err != nil || len(addrs) == 0 {
		logger.Warn("could not resolve upstream at startup, resolving per request", "host", host, "error", err)
		return ""
	}
	addr := net.JoinHostPort(addrs[0], port)
	logger.Info("upstream resolved once", "host", host, "address", addr)
	return addr
}

// newUpstreamTransport returns a transport that dials pinned for every
// connection to target (host:port) and resolves any other address normally.
func newUpstreamTransport(target, pinned string) http.RoundTripper {
	base := http.DefaultTransport.(*http.Transport).Clone()
	if pinned == "" {
		return base
	}
	dialer := &net.Dialer{Timeout: 30 * time.Second, KeepAlive: 30 * time.Second}
	base.DialContext = func(ctx context.Context, network, address string) (net.Conn, error) {
		if address == target {
			address = pinned
		}
		return dialer.DialContext(ctx, network, address)
	}
	return base
}

const (
	defaultStreamSeconds = 30
	maxStreamSeconds     = 900
)

// streamTick is the gap between lines of "/stream".
var streamTick = time.Second

// handleStream writes one "data: <n>" line per tick for ?seconds=N (default 30,
// at most 900), flushing each, then ends. It pushes the write deadline out on
// every line so the server's write timeout does not cut a long stream.
func handleStream(w http.ResponseWriter, r *http.Request) {
	seconds := defaultStreamSeconds
	if raw := r.URL.Query().Get("seconds"); raw != "" {
		n, err := strconv.Atoi(raw)
		if err != nil || n < 1 || n > maxStreamSeconds {
			respondJSON(w, http.StatusBadRequest, map[string]string{
				"error": fmt.Sprintf("seconds=%q is not a duration: set it to a whole number from 1 to %d", raw, maxStreamSeconds),
			})
			return
		}
		seconds = n
	}

	rc := http.NewResponseController(w)
	w.Header().Set("Content-Type", "text/event-stream")
	w.Header().Set("Cache-Control", "no-cache")
	w.WriteHeader(http.StatusOK)
	_ = rc.Flush()

	ticker := time.NewTicker(streamTick)
	defer ticker.Stop()
	for i := 1; i <= seconds; i++ {
		select {
		case <-r.Context().Done():
			return
		case <-ticker.C:
		}
		// An error here means the writer has no deadline to move, as in tests.
		_ = rc.SetWriteDeadline(time.Now().Add(writeTimeout))
		if _, err := fmt.Fprintf(w, "data: %d\n\n", i); err != nil {
			return
		}
		_ = rc.Flush()
	}
}
