// SPDX-License-Identifier: Apache-2.0

package traffic

import (
	"os"
	"path/filepath"
	"strings"
	"testing"
)

// fakeJobKubectl puts a fake kubectl first on PATH and returns the file it logs
// its arguments to. script is the body of a POSIX shell script.
func fakeJobKubectl(t *testing.T, script string) string {
	t.Helper()
	dir := t.TempDir()
	log := filepath.Join(dir, "calls.log")
	body := "#!/bin/sh\necho \"$*\" >>'" + log + "'\n" + script
	if err := os.WriteFile(filepath.Join(dir, "kubectl"), []byte(body), 0o755); err != nil { //nolint:gosec // test stub must be executable
		t.Fatal(err)
	}
	t.Setenv("PATH", dir+string(os.PathListSeparator)+os.Getenv("PATH"))
	return log
}

// trafficJob is a traffic-k6 Job as start.sh creates it, with the given status.
func trafficJob(status string) string {
	return `{
  "metadata": {"name": "traffic-k6", "labels": {"app": "traffic-k6", "traffic-profile": "spike"}},
  "spec": {"template": {"spec": {"containers": [{"name": "k6", "env": [
    {"name": "TRAFFIC_TARGET", "value": "http://go-api.go-api.svc.cluster.local:8080/"},
    {"name": "TRAFFIC_RPS", "value": "10"},
    {"name": "TRAFFIC_DURATION", "value": ""}
  ]}]}}},
  "status": ` + status + `
}`
}

func TestReadRun(t *testing.T) {
	const started = `"startTime": "2026-12-07T10:00:00Z"`
	tests := []struct {
		name string
		job  string
		want Run
	}{
		{
			name: "a job with no finished pod is running",
			job:  trafficJob(`{` + started + `, "active": 1}`),
			want: Run{State: StateRunning, Profile: "spike", RPS: 10,
				Target: "http://go-api.go-api.svc.cluster.local:8080/", StartedAt: "2026-12-07T10:00:00Z"},
		},
		{
			name: "a job whose pod succeeded is completed",
			job:  trafficJob(`{` + started + `, "succeeded": 1}`),
			want: Run{State: StateCompleted, Profile: "spike", RPS: 10,
				Target: "http://go-api.go-api.svc.cluster.local:8080/", StartedAt: "2026-12-07T10:00:00Z"},
		},
		{
			name: "a job whose pod failed is failed",
			job:  trafficJob(`{` + started + `, "failed": 1}`),
			want: Run{State: StateFailed, Profile: "spike", RPS: 10,
				Target: "http://go-api.go-api.svc.cluster.local:8080/", StartedAt: "2026-12-07T10:00:00Z"},
		},
		{
			name: "a job the controller has not started yet is running, with no start time",
			job:  trafficJob(`{}`),
			want: Run{State: StateRunning, Profile: "spike", RPS: 10,
				Target: "http://go-api.go-api.svc.cluster.local:8080/"},
		},
		{
			// ttlSecondsAfterFinished deletes a finished job, and stop.sh
			// deletes the namespace: kubectl --ignore-not-found prints nothing.
			name: "no job is none",
			job:  "",
			want: Run{State: StateNone},
		},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			log := fakeJobKubectl(t, "printf '%s' '"+tt.job+"'\n")
			got, err := ReadRun(t.Context())
			if err != nil {
				t.Fatal(err)
			}
			if got != tt.want {
				t.Errorf("ReadRun = %+v, want %+v", got, tt.want)
			}
			// One read: every field comes from the same answer.
			calls, err := os.ReadFile(log)
			if err != nil {
				t.Fatal(err)
			}
			if want := "get job traffic-k6 -n traffic -o json --ignore-not-found\n"; string(calls) != want {
				t.Errorf("kubectl calls = %q, want %q", calls, want)
			}
		})
	}
}

func TestReadRun_Failures(t *testing.T) {
	t.Run("an unreachable cluster is an error, not none", func(t *testing.T) {
		fakeJobKubectl(t, "echo 'Unable to connect to the server: dial tcp 127.0.0.1:6443: connect: connection refused' >&2\nexit 1\n")
		if _, err := ReadRun(t.Context()); err == nil || !strings.Contains(err.Error(), "connection refused") {
			t.Errorf("ReadRun error = %v, want kubectl's reason", err)
		}
	})
	t.Run("an answer that is not a job is an error", func(t *testing.T) {
		fakeJobKubectl(t, "echo 'not json'\n")
		if _, err := ReadRun(t.Context()); err == nil {
			t.Error("expected a parse error")
		}
	})
	t.Run("an rps that is not a number is left out", func(t *testing.T) {
		job := strings.Replace(trafficJob(`{"active": 1}`), `"value": "10"`, `"value": "lots"`, 1)
		fakeJobKubectl(t, "printf '%s' '"+job+"'\n")
		got, err := ReadRun(t.Context())
		if err != nil {
			t.Fatal(err)
		}
		if got.State != StateRunning || got.RPS != 0 {
			t.Errorf("ReadRun = %+v, want running with no rps", got)
		}
	})
}
