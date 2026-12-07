// SPDX-License-Identifier: Apache-2.0

package httpapi

import (
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/snowops-oss/snowopslabs/internal/config"
	"github.com/snowops-oss/snowopslabs/internal/traffic"
)

// newTrafficServer builds a server whose project root carries a couple of k6
// profiles, so profile discovery and validation exercise the real filesystem.
func newTrafficServer(t *testing.T) *Server {
	t.Helper()
	root := t.TempDir()
	dir := filepath.Join(root, traffic.ScriptDir, "profiles")
	if err := os.MkdirAll(dir, 0o755); err != nil {
		t.Fatal(err)
	}
	for _, name := range []string{"steady", "spike", "soak"} {
		if err := os.WriteFile(filepath.Join(dir, name+".js"), []byte("// k6"), 0o644); err != nil {
			t.Fatal(err)
		}
	}
	return &Server{cfg: &config.Config{ProjectRoot: root, StateDir: filepath.Join(root, ".labctl")}}
}

func TestHandleTrafficInfo_ListsProfiles(t *testing.T) {
	s := newTrafficServer(t)
	req := httptest.NewRequest(http.MethodGet, "/api/traffic", nil)
	w := httptest.NewRecorder()
	s.handleTrafficInfo(w, req)

	if w.Code != http.StatusOK {
		t.Fatalf("GET /traffic = %d, want 200", w.Code)
	}
	var body struct {
		Profiles []string `json:"profiles"`
	}
	if err := json.NewDecoder(w.Body).Decode(&body); err != nil {
		t.Fatalf("decode: %v", err)
	}
	// Sorted by discovery: soak, spike, steady.
	if got := strings.Join(body.Profiles, ","); got != "soak,spike,steady" {
		t.Errorf("profiles = %q, want soak,spike,steady", got)
	}
	if w.Header().Get("ETag") == "" {
		t.Error("traffic info should carry an ETag")
	}
}

// startBody posts a JSON body to handleTrafficStart and returns the recorder.
func postStart(t *testing.T, s *Server, body string) *httptest.ResponseRecorder {
	t.Helper()
	req := httptest.NewRequest(http.MethodPost, "/api/traffic/start", strings.NewReader(body))
	w := httptest.NewRecorder()
	s.handleTrafficStart(w, req)
	return w
}

func TestHandleTrafficStart_RejectsBadInput(t *testing.T) {
	s := newTrafficServer(t)
	cases := []struct {
		name string
		body string
		code int
	}{
		{"malformed json", "{not json", http.StatusBadRequest},
		{"unknown profile", `{"profile":"nope","rps":10}`, http.StatusBadRequest},
		{"missing profile", `{"rps":10}`, http.StatusBadRequest},
		{"rps too low", `{"profile":"steady","rps":0}`, http.StatusBadRequest},
		{"rps too high", `{"profile":"steady","rps":99999}`, http.StatusBadRequest},
		{"bad duration", `{"profile":"steady","rps":10,"duration":"soon"}`, http.StatusBadRequest},
		{"non-http target", `{"profile":"steady","rps":10,"target":"ftp://x"}`, http.StatusBadRequest},
	}
	for _, c := range cases {
		t.Run(c.name, func(t *testing.T) {
			if got := postStart(t, s, c.body).Code; got != c.code {
				t.Errorf("body %q: got %d, want %d", c.body, got, c.code)
			}
		})
	}
}

// stubTrafficKubectl puts a kubectl first on PATH that runs script.
func stubTrafficKubectl(t *testing.T, script string) {
	t.Helper()
	dir := t.TempDir()
	if err := os.WriteFile(filepath.Join(dir, "kubectl"), []byte("#!/bin/sh\n"+script), 0o755); err != nil { //nolint:gosec // test stub must be executable
		t.Fatal(err)
	}
	t.Setenv("PATH", dir+string(os.PathListSeparator)+os.Getenv("PATH"))
}

func getTrafficStatus(s *Server) *httptest.ResponseRecorder {
	req := httptest.NewRequest(http.MethodGet, "/api/traffic/status", nil)
	w := httptest.NewRecorder()
	s.handleTrafficStatus(w, req)
	return w
}

// The Traffic page polls this, so it answers from the Job alone: the profile
// and rate of the run that is on, whatever the form shows.
func TestHandleTrafficStatus_ReportsTheRunningJob(t *testing.T) {
	s := newTrafficServer(t)
	stubTrafficKubectl(t, `cat <<'EOF'
{"metadata": {"labels": {"traffic-profile": "spike"}},
 "spec": {"template": {"spec": {"containers": [{"env": [
   {"name": "TRAFFIC_TARGET", "value": "http://go-api.go-api.svc.cluster.local:8080/"},
   {"name": "TRAFFIC_RPS", "value": "10"}]}]}}},
 "status": {"startTime": "2026-12-07T10:00:00Z", "active": 1}}
EOF
`)
	w := getTrafficStatus(s)
	if w.Code != http.StatusOK {
		t.Fatalf("GET /traffic/status = %d, want 200: %s", w.Code, w.Body)
	}
	var got traffic.Run
	if err := json.NewDecoder(w.Body).Decode(&got); err != nil {
		t.Fatal(err)
	}
	want := traffic.Run{State: "running", Profile: "spike", RPS: 10,
		Target: "http://go-api.go-api.svc.cluster.local:8080/", StartedAt: "2026-12-07T10:00:00Z"}
	if got != want {
		t.Errorf("status = %+v, want %+v", got, want)
	}
}

func TestHandleTrafficStatus_NoJobIsNone(t *testing.T) {
	s := newTrafficServer(t)
	stubTrafficKubectl(t, "exit 0\n")
	w := getTrafficStatus(s)
	if w.Code != http.StatusOK || strings.TrimSpace(w.Body.String()) != `{"state":"none"}` {
		t.Errorf("GET /traffic/status = %d %s, want 200 {\"state\":\"none\"}", w.Code, w.Body)
	}
}

// A cluster that does not answer must not read as "no traffic".
func TestHandleTrafficStatus_UnreachableClusterIsUnavailable(t *testing.T) {
	s := newTrafficServer(t)
	stubTrafficKubectl(t, "echo 'Unable to connect to the server: connection refused' >&2\nexit 1\n")
	w := getTrafficStatus(s)
	if w.Code != http.StatusServiceUnavailable {
		t.Fatalf("GET /traffic/status = %d, want 503", w.Code)
	}
	if !strings.Contains(w.Body.String(), "connection refused") {
		t.Errorf("problem = %s, want kubectl's reason", w.Body)
	}
}
