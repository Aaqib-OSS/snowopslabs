package main

import (
	"context"
	"errors"
	"net"
	"net/http"
	"net/http/httptest"
	"slices"
	"strconv"
	"strings"
	"testing"
	"time"
)

func setHealthCheck(t *testing.T, on bool) {
	t.Helper()
	prev := healthCheckDatabase
	healthCheckDatabase = on
	t.Cleanup(func() { healthCheckDatabase = prev })
}

func TestHealth_ChecksTheDatabaseOnlyWhenAsked(t *testing.T) {
	tests := []struct {
		name   string
		on     bool
		db     database
		status int
		check  string
	}{
		{"flag off ignores a dead database", false, &fakeDB{err: errors.New("down")}, http.StatusOK, ""},
		{"flag on without a database stays healthy", true, nil, http.StatusOK, ""},
		{"flag on with a live database is healthy", true, &fakeDB{}, http.StatusOK, ""},
		{"flag on with a failing ping is 503 naming the database", true, &fakeDB{err: errors.New("down")}, http.StatusServiceUnavailable, "database"},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			handlerEnv(t, "")
			setHealthCheck(t, tt.on)
			withDatabase(t, tt.db)
			code, body := serve(t, handleHealth, "/health")
			if code != tt.status {
				t.Fatalf("/health = %d, want %d: %v", code, tt.status, body)
			}
			got, _ := body["check"].(string)
			if got != tt.check {
				t.Errorf("failing check = %q, want %q", got, tt.check)
			}
		})
	}
}

// hangingDB blocks until the ping's context ends.
type hangingDB struct{ fakeDB }

func (*hangingDB) ping(ctx context.Context) error { <-ctx.Done(); return ctx.Err() }

func TestHealth_HungDatabaseFailsWithinTheTimeout(t *testing.T) {
	handlerEnv(t, "")
	setHealthCheck(t, true)
	withDatabase(t, &hangingDB{})
	prev := healthDBTimeout
	healthDBTimeout = 50 * time.Millisecond
	t.Cleanup(func() { healthDBTimeout = prev })
	start := time.Now()
	code, _ := serve(t, handleHealth, "/health")
	if code != http.StatusServiceUnavailable || time.Since(start) > 2*time.Second {
		t.Fatalf("/health = %d after %v, want 503 within the timeout", code, time.Since(start))
	}
}

func TestParseUpstreamResolve(t *testing.T) {
	tests := []struct {
		raw, want string
		wantErr   string
	}{
		{"", resolvePerRequest, ""},
		{"per-request", resolvePerRequest, ""},
		{"once", resolveOnce, ""},
		{"forever", "", `set it to "once"`},
	}
	for _, tt := range tests {
		t.Run(tt.raw, func(t *testing.T) {
			got, err := parseUpstreamResolve(tt.raw)
			if tt.wantErr != "" {
				if err == nil || !strings.Contains(err.Error(), tt.wantErr) {
					t.Fatalf("error = %v, want it to contain %q", err, tt.wantErr)
				}
				return
			}
			if err != nil || got != tt.want {
				t.Fatalf("got %q, %v; want %q", got, err, tt.want)
			}
		})
	}
}

func TestUpstreamHostPort(t *testing.T) {
	tests := []struct {
		url, host, port string
		bad             bool
	}{
		{"http://dep:8080/x", "dep", "8080", false},
		{"http://dep", "dep", "80", false},
		{"https://dep/x", "dep", "443", false},
		{"/nohost", "", "", true},
	}
	for _, tt := range tests {
		h, p, err := upstreamHostPort(tt.url)
		if (err != nil) != tt.bad || h != tt.host || p != tt.port {
			t.Errorf("%s = %q %q %v", tt.url, h, p, err)
		}
	}
}

// answerer is a loopback server that answers with its name.
func answerer(t *testing.T, name string, hosts chan<- string) *httptest.Server {
	t.Helper()
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if hosts != nil {
			hosts <- r.Host
		}
		_, _ = w.Write([]byte(name))
	}))
	t.Cleanup(srv.Close)
	return srv
}

func TestResolveOnce_KeepsDiallingTheFirstAddress(t *testing.T) {
	handlerEnv(t, "")
	hosts := make(chan string, 4)
	first := answerer(t, "first", hosts)
	_, port, _ := net.SplitHostPort(first.Listener.Addr().String())

	answer := "127.0.0.1"
	prevLookup := lookupHost
	lookupHost = func(context.Context, string) ([]string, error) { return []string{answer}, nil }
	t.Cleanup(func() { lookupHost = prevLookup })

	rawURL := "http://api.example.test:" + port
	pinned := resolveUpstreamOnce(context.Background(), rawURL)
	if pinned != "127.0.0.1:"+port {
		t.Fatalf("pinned = %q", pinned)
	}
	client := &http.Client{Transport: newUpstreamTransport("api.example.test:"+port, pinned)}

	get := func() string {
		resp, err := client.Get(rawURL)
		if err != nil {
			t.Fatalf("call failed: %v", err)
		}
		defer resp.Body.Close()
		b := make([]byte, 16)
		n, _ := resp.Body.Read(b)
		return string(b[:n])
	}
	if got := get(); got != "first" {
		t.Fatalf("first call reached %q", got)
	}
	// The name now points at the second server; the pinned address must hold.
	answer = "127.0.0.2"
	if got := get(); got != "first" {
		t.Errorf("after the name moved, call reached %q, want first", got)
	}
	if h := <-hosts; h != "api.example.test:"+port {
		t.Errorf("Host header = %q, want the URL's host", h)
	}
}

func TestResolveOnce_FallsBackWhenResolvingFails(t *testing.T) {
	logs := handlerEnv(t, "")
	prevLookup := lookupHost
	lookupHost = func(context.Context, string) ([]string, error) { return nil, errors.New("no such host") }
	t.Cleanup(func() { lookupHost = prevLookup })
	if got := resolveUpstreamOnce(context.Background(), "http://dep:8080"); got != "" {
		t.Fatalf("pinned = %q, want none", got)
	}
	if !strings.Contains(logs.String(), "resolving per request") {
		t.Errorf("fallback not logged: %s", logs.String())
	}
	if got := resolveUpstreamOnce(context.Background(), "/nohost"); got != "" {
		t.Errorf("a URL with no host pinned %q", got)
	}
}

func TestNewUpstreamTransport_UnpinnedResolvesPerRequest(t *testing.T) {
	srv := answerer(t, "ok", nil)
	client := &http.Client{Transport: newUpstreamTransport("", "")}
	resp, err := client.Get(srv.URL)
	if err != nil {
		t.Fatal(err)
	}
	resp.Body.Close()
}

func TestStream_SendsOneLinePerTickThenEnds(t *testing.T) {
	prev := streamTick
	streamTick = time.Millisecond
	t.Cleanup(func() { streamTick = prev })
	tests := []struct {
		query     string
		status    int
		wantLines int
	}{
		{"?seconds=3", http.StatusOK, 3},
		{"", http.StatusOK, defaultStreamSeconds},
		{"?seconds=0", http.StatusBadRequest, 0},
		{"?seconds=901", http.StatusBadRequest, 0},
		{"?seconds=abc", http.StatusBadRequest, 0},
	}
	for _, tt := range tests {
		t.Run(tt.query, func(t *testing.T) {
			srv := httptest.NewServer(http.HandlerFunc(handleStream))
			defer srv.Close()
			resp, err := http.Get(srv.URL + "/stream" + tt.query)
			if err != nil {
				t.Fatal(err)
			}
			defer resp.Body.Close()
			if resp.StatusCode != tt.status {
				t.Fatalf("status = %d, want %d", resp.StatusCode, tt.status)
			}
			if tt.status != http.StatusOK {
				return
			}
			if ct := resp.Header.Get("Content-Type"); ct != "text/event-stream" {
				t.Errorf("Content-Type = %q", ct)
			}
			var buf strings.Builder
			b := make([]byte, 4096)
			for {
				n, err := resp.Body.Read(b)
				buf.Write(b[:n])
				if err != nil {
					break
				}
			}
			var lines []string
			for _, l := range strings.Split(buf.String(), "\n") {
				if l != "" {
					lines = append(lines, l)
				}
			}
			if len(lines) != tt.wantLines || lines[0] != "data: 1" || lines[len(lines)-1] != "data: "+strconv.Itoa(tt.wantLines) {
				t.Errorf("got %d lines %v, want %d ending data: %d", len(lines), lines, tt.wantLines, tt.wantLines)
			}
		})
	}
}

func TestStream_OutlivesTheServerWriteTimeout(t *testing.T) {
	prevTick := streamTick
	streamTick = 40 * time.Millisecond
	t.Cleanup(func() { streamTick = prevTick })
	srv := httptest.NewUnstartedServer(accessLogAndMeter(http.HandlerFunc(handleStream)))
	srv.Config.WriteTimeout = 100 * time.Millisecond
	srv.Start()
	defer srv.Close()
	// writeTimeout is a const, so the handler extends by 10s per line: the
	// 5 lines (200ms) outlast the 100ms server timeout.
	resp, err := http.Get(srv.URL + "?seconds=5")
	if err != nil {
		t.Fatal(err)
	}
	defer resp.Body.Close()
	b := make([]byte, 4096)
	total := ""
	for {
		n, err := resp.Body.Read(b)
		total += string(b[:n])
		if err != nil {
			break
		}
	}
	if strings.Count(total, "data: ") != 5 {
		t.Errorf("stream was cut: %q", total)
	}
}

func TestVersion_ListsFeatures(t *testing.T) {
	handlerEnv(t, "")
	_, body := serve(t, handleVersion, "/version")
	raw, _ := body["features"].([]any)
	var got []string
	for _, f := range raw {
		got = append(got, f.(string))
	}
	for _, want := range []string{"database", "health-database", "resolve-once", "stream"} {
		if !slices.Contains(got, want) {
			t.Errorf("features %v lack %q", got, want)
		}
	}
}

func TestStream_IsAKnownRoute(t *testing.T) {
	if routeLabel("/stream") != "/stream" {
		t.Error("/stream is metered as other")
	}
}

// accessLogAndMeter wraps h as the server does, so the status recorder sits
// between the handler and the connection.
func accessLogAndMeter(h http.Handler) http.Handler { return instrument(h) }
