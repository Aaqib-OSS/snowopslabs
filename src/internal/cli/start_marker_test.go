// SPDX-License-Identifier: Apache-2.0

package cli

import (
	"path/filepath"
	"strings"
	"testing"

	"github.com/snowops-oss/snowopslabs/internal/labtest"
)

const noIncident = "No incident is active. Inject one with: labctl incident inject --random"

// While start builds the lab in one terminal, status and hint in another say
// so instead of offering to inject something else.
func TestIncidentStatus_WhileStartIsBuilding(t *testing.T) {
	l := newTerminal(t)
	l.mustRun("incident", "list")
	marker, err := markStart(t.Context(), cfg.StateDir)
	if err != nil {
		t.Fatal(err)
	}

	for name, got := range map[string]string{
		"status": l.mustRun("incident", "status").stdout,
		"hint":   l.run("incident", "hint").stderr,
	} {
		if !strings.Contains(got, "labctl start is still building your lab") || strings.Contains(got, "inject --random") {
			t.Errorf("incident %s during start = %q", name, got)
		}
	}
	if r := l.run("start", labtest.Fault); r.exitCode() != 1 || !strings.Contains(r.stderr, "already running in another terminal") {
		t.Errorf("a second start: exit %d, stderr %q; want it refused", r.exitCode(), r.stderr)
	}

	marker.end(true)
	if got := l.mustRun("incident", "status").stdout; !strings.Contains(got, noIncident) {
		t.Errorf("status after start ended = %q", got)
	}
}

// A start that failed leaves no incident; status says to run it again, and
// stops saying so once a start completes.
func TestIncidentStatus_AfterStartFailed(t *testing.T) {
	l := newTerminal(t)
	quickWaits(t)
	labNotRunning(t, l)
	up := readFixture(t, l, "runtimes/k3d/up.sh")
	l.Write(t, "runtimes/k3d/up.sh", "#!/usr/bin/env bash\necho 'port 6443 is in use' >&2\nexit 3\n")
	if r := l.run("start", labtest.Fault); r.exitCode() != 1 {
		t.Fatalf("start with a broken runtime ended with exit %d", r.exitCode())
	}
	if got := l.mustRun("incident", "status").stdout; !strings.Contains(got, "labctl start did not finish") {
		t.Errorf("status after a failed start = %q", got)
	}

	l.Write(t, "runtimes/k3d/up.sh", up)
	l.mustRun("start", labtest.Fault)
	l.mustRun("incident", "resolve")
	if got := l.mustRun("incident", "status").stdout; !strings.Contains(got, noIncident) {
		t.Errorf("status after a completed start = %q", got)
	}
}

// Injecting and solving an incident by hand after a failed start ends the
// advice to run start again.
func TestIncidentStatus_FailedStartThenAnotherIncident(t *testing.T) {
	l := newTerminal(t)
	l.mustRun("incident", "list")
	marker, err := markStart(t.Context(), cfg.StateDir)
	if err != nil {
		t.Fatal(err)
	}
	marker.end(false)
	l.mustRun("incident", "inject", labtest.Fault)
	l.mustRun("incident", "resolve")
	if got := l.mustRun("incident", "status").stdout; !strings.Contains(got, noIncident) {
		t.Errorf("status = %q, want the usual advice", got)
	}
}

func TestMarkStart_StateDirCannotBeCreated(t *testing.T) {
	l := newTerminal(t)
	l.Write(t, "a-file", "")
	if _, err := markStart(t.Context(), filepath.Join(l.Root, "a-file", "state")); err == nil {
		t.Error("markStart succeeded under a regular file")
	}
	l.Write(t, "state/"+startMarkerFile+"/keep", "")
	if _, err := markStart(t.Context(), filepath.Join(l.Root, "state")); err == nil {
		t.Error("markStart locked a directory")
	}
}
