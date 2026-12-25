// SPDX-License-Identifier: Apache-2.0

package cli

import (
	"encoding/json"
	"io"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/snowops-oss/snowopslabs/internal/catalog"
	"github.com/snowops-oss/snowopslabs/internal/config"
	"github.com/snowops-oss/snowopslabs/internal/labtest"
	"github.com/snowops-oss/snowopslabs/internal/usage"
)

// usageReceiver stands in for the maintainers' endpoint and keeps every
// event it is sent.
type usageReceiver struct {
	srv    *httptest.Server
	mu     sync.Mutex
	status int
	delay  time.Duration
	hits   int
	events []map[string]any
	raw    []string
}

func newUsageReceiver(t *testing.T) *usageReceiver {
	t.Helper()
	r := &usageReceiver{status: http.StatusAccepted}
	r.srv = httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, req *http.Request) {
		data, _ := io.ReadAll(req.Body)
		r.mu.Lock()
		r.hits++
		status, delay := r.status, r.delay
		var batch []map[string]any
		if json.Unmarshal(data, &batch) == nil && status == http.StatusAccepted && delay == 0 {
			r.events = append(r.events, batch...)
			r.raw = append(r.raw, string(data))
		}
		r.mu.Unlock()
		time.Sleep(delay)
		w.WriteHeader(status)
	}))
	t.Cleanup(r.srv.Close)
	t.Setenv(usage.EnvURL, r.srv.URL)
	return r
}

func (r *usageReceiver) got() (hits int, events []map[string]any) {
	r.mu.Lock()
	defer r.mu.Unlock()
	return r.hits, append([]map[string]any(nil), r.events...)
}

// usageTerminalAs makes the consent question see a terminal, or not.
func usageTerminalAs(t *testing.T, isTerminal bool) {
	t.Helper()
	saved := usageTerminal
	usageTerminal = func() bool { return isTerminal }
	t.Cleanup(func() { usageTerminal = saved })
}

func usageFile(l *terminal, name string) string { return filepath.Join(l.Home, name) }

func fileExists(path string) bool {
	_, err := os.Stat(path)
	return err == nil
}

// fixHandByHand injects the demo fault and removes its marker, as a learner
// would, so the next `incident status` says RESOLVED.
func fixHandByHand(t *testing.T, l *terminal) {
	t.Helper()
	l.mustRun("incident", "inject", labtest.Fault)
	l.remove(faultMarker)
}

func TestUsage_OffRecordsAndConnectsToNothing(t *testing.T) {
	l := newTerminal(t)
	usageTerminalAs(t, false)
	rcv := newUsageReceiver(t)

	fixHandByHand(t, l)
	r := l.mustRun("incident", "status")
	if !strings.Contains(r.stdout, "RESOLVED - detection check") {
		t.Fatalf("the fix was not confirmed:\n%s", r.stdout)
	}

	if hits, _ := rcv.got(); hits != 0 {
		t.Errorf("the receiver got %d requests with counts off", hits)
	}
	for _, f := range []string{"usage.json", "usage-outbox.jsonl", "usage-first-fault_resolved"} {
		if fileExists(usageFile(l, f)) {
			t.Errorf("%s was written with counts off", f)
		}
	}
}

func TestUsage_NeverAskedWithoutATerminalOrWithCIOrDoNotTrack(t *testing.T) {
	tests := []struct {
		name     string
		terminal bool
		env      map[string]string
	}{
		{"no terminal", false, nil},
		{"CI", true, map[string]string{"CI": "true"}},
		{"DO_NOT_TRACK", true, map[string]string{"DO_NOT_TRACK": "1"}},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			l := newTerminal(t)
			addStartFault(t, l, defaultStartFault, "CrashLoop: demo", "demo-app keeps restarting")
			usageTerminalAs(t, tt.terminal)
			for k, v := range tt.env {
				t.Setenv(k, v)
			}
			rcv := newUsageReceiver(t)
			l.stdin = "y\n"

			r := l.mustRun("start")

			if strings.Contains(r.stdout, "anonymous usage counts") {
				t.Errorf("the question was asked:\n%s", r.stdout)
			}
			if fileExists(usageFile(l, "usage.json")) {
				t.Error("an answer was saved without a question")
			}
			if hits, _ := rcv.got(); hits != 0 {
				t.Errorf("the receiver got %d requests", hits)
			}
		})
	}
}

func TestUsage_StartAsksOnceAfterTheBrief(t *testing.T) {
	l := newTerminal(t)
	addStartFault(t, l, defaultStartFault, "CrashLoop: demo", "demo-app keeps restarting")
	usageTerminalAs(t, true)
	rcv := newUsageReceiver(t)

	l.stdin = "y\n"
	r := l.mustRun("start")
	brief := strings.Index(r.stdout, "When incident status says resolved")
	ask := strings.Index(r.stdout, usage.Prompt)
	if brief < 0 || ask < brief {
		t.Fatalf("the question does not come after the success output:\n%s", r.stdout)
	}
	if got := l.Home; !fileExists(filepath.Join(got, "usage.json")) {
		t.Fatal("the answer was not saved")
	}
	_, events := rcv.got()
	if len(events) != 1 || events[0]["event"] != "init_succeeded" || events[0]["first"] != true {
		t.Fatalf("events after y = %v, want one first init_succeeded", events)
	}
	if _, has := events[0]["item"]; has {
		t.Errorf("init_succeeded carries an item: %v", events[0])
	}

	l.mustRun("incident", "resolve")
	l.stdin = "n\n"
	r = l.mustRun("start")
	if strings.Contains(r.stdout, "anonymous usage counts") {
		t.Errorf("the question came back:\n%s", r.stdout)
	}
	_, events = rcv.got()
	if len(events) != 2 || events[1]["first"] != false {
		t.Errorf("second start events = %v, want a second init_succeeded with first false", events)
	}
}

func TestUsage_EnterAndEndOfInputStayOff(t *testing.T) {
	for _, input := range []string{"\n", "", "no\n", "sure\n"} {
		t.Run(strings.TrimSpace(input)+"|", func(t *testing.T) {
			l := newTerminal(t)
			addStartFault(t, l, defaultStartFault, "CrashLoop: demo", "demo-app keeps restarting")
			usageTerminalAs(t, true)
			rcv := newUsageReceiver(t)

			l.stdin = input
			r := l.mustRun("start")
			if !strings.Contains(r.stdout, usage.Prompt) {
				t.Fatalf("no question:\n%s", r.stdout)
			}
			if hits, _ := rcv.got(); hits != 0 {
				t.Errorf("the receiver got %d requests after %q", hits, input)
			}
			data, err := os.ReadFile(usageFile(l, "usage.json"))
			if err != nil || !strings.Contains(string(data), `"enabled":false`) || !strings.Contains(string(data), `"asked":true`) {
				t.Errorf("saved setting = %q, %v; want enabled false, asked true", data, err)
			}
		})
	}
}

func TestUsage_SuccessesAreCountedWithTheirItems(t *testing.T) {
	l := newTerminal(t)
	writeCourse(t, l)
	usageTerminalAs(t, false)
	rcv := newUsageReceiver(t)
	l.mustRun("usage", "on")

	fixHandByHand(t, l)
	l.mustRun("incident", "status")

	l.mustRun("path", "start", "course")
	l.Write(t, "learn/course/DONE", "")
	l.mustRun("path", "next", "course")

	l.mustRun("challenge", "start", labtest.Challenge)
	l.remove(faultMarker)
	l.mustRun("challenge", "submit")

	_, events := rcv.got()
	want := []struct{ event, item string }{
		{"fault_resolved", labtest.Fault},
		{"module_passed", "first"},
		{"challenge_passed", labtest.Challenge},
	}
	if len(events) != len(want) {
		t.Fatalf("got %d events %v, want %d", len(events), events, len(want))
	}
	for i, w := range want {
		e := events[i]
		if e["event"] != w.event || e["item"] != w.item || e["first"] != true {
			t.Errorf("event %d = %v, want %s %s first", i, e, w.event, w.item)
		}
		if e["profile"] != "k3d" || e["version"] == "" || e["os"] == "" || e["arch"] == "" || e["day"] == "" {
			t.Errorf("event %d is missing a field: %v", i, e)
		}
	}
}

func TestUsage_FailedAndEscapeHatchStepsSendNothing(t *testing.T) {
	l := newTerminal(t)
	usageTerminalAs(t, false)
	rcv := newUsageReceiver(t)
	l.mustRun("usage", "on")

	l.mustRun("incident", "inject", labtest.Fault)
	l.mustRun("incident", "status") // not resolved
	l.mustRun("incident", "resolve")
	l.mustRun("challenge", "start", labtest.Challenge)
	if r := l.run("challenge", "submit"); r.exitCode() != 1 { // fails
		t.Fatalf("a failing submit exited %d, want 1:\n%s", r.exitCode(), r.stdout)
	}

	if hits, _ := rcv.got(); hits != 0 {
		t.Errorf("the receiver got %d requests, want none: only passes count", hits)
	}
	if fileExists(usageFile(l, "usage-outbox.jsonl")) {
		t.Error("something was queued for a step that did not pass")
	}
}

func TestUsage_ExternalContentIsSentAsExternal(t *testing.T) {
	l := newTerminal(t)
	usageTerminalAs(t, false)
	rcv := newUsageReceiver(t)
	extra := t.TempDir()
	copyItem(t, l, "incidents", labtest.Fault, extra, "ext-secret-fault")
	t.Setenv(catalog.ContentPathEnv, extra)
	l.mustRun("usage", "on")

	l.mustRun("incident", "inject", "ext-secret-fault")
	if err := os.Remove(filepath.Join(extra, "incidents", "ext-secret-fault", "BROKEN")); err != nil {
		t.Fatal(err)
	}
	l.mustRun("incident", "status")

	_, events := rcv.got()
	if len(events) != 1 || events[0]["item"] != "external" {
		t.Fatalf("events = %v, want one with item external", events)
	}
	if strings.Contains(rcv.raw[0], "ext-secret-fault") {
		t.Errorf("the external name was sent: %s", rcv.raw[0])
	}
}

func TestUsage_ReceiverTroubleChangesNothingTheUserSees(t *testing.T) {
	tests := []struct {
		name  string
		setup func(r *usageReceiver)
	}{
		{"down", func(r *usageReceiver) { r.srv.Close() }},
		{"slow", func(r *usageReceiver) { r.delay = usage.Deadline + time.Second }},
		{"500", func(r *usageReceiver) { r.status = http.StatusInternalServerError }},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			l := newTerminal(t)
			usageTerminalAs(t, false)
			rcv := newUsageReceiver(t)
			l.mustRun("usage", "on")
			tt.setup(rcv)

			fixHandByHand(t, l)
			got := l.run("incident", "status")

			if got.err != nil || got.exitCode() != 0 {
				t.Fatalf("status failed with the receiver %s: %v", tt.name, got.err)
			}
			if !strings.Contains(got.stdout, "RESOLVED - detection check") || got.stderr != "" {
				t.Errorf("output changed with the receiver %s:\nstdout:\n%s\nstderr:\n%s", tt.name, got.stdout, got.stderr)
			}
			data, err := os.ReadFile(usageFile(l, "usage-outbox.jsonl"))
			if err != nil || strings.Count(string(data), `"fault_resolved"`) != 1 {
				t.Errorf("the event is not kept for the next command: %q, %v", data, err)
			}
		})
	}
}

func TestUsage_OutputIsTheSameWhateverTheSetting(t *testing.T) {
	statusAfterFix := func(on bool) string {
		l := newTerminal(t)
		usageTerminalAs(t, false)
		newUsageReceiver(t)
		if on {
			l.mustRun("usage", "on")
		}
		fixHandByHand(t, l)
		return l.transcript(l.mustRun("incident", "status"))
	}
	if off, on := statusAfterFix(false), statusAfterFix(true); off != on {
		t.Errorf("counts change what incident status prints:\n--- off ---\n%s\n--- on ---\n%s", off, on)
	}
}

func TestUsage_ShowMatchesWhatIsPosted(t *testing.T) {
	l := newTerminal(t)
	usageTerminalAs(t, false)
	rcv := newUsageReceiver(t)
	l.mustRun("usage", "on")

	shown := l.mustRun("usage", "show")
	if hits, _ := rcv.got(); hits != 0 || fileExists(usageFile(l, "usage-outbox.jsonl")) {
		t.Fatal("usage show sent or queued something")
	}
	var lines []string
	for ln := range strings.SplitSeq(shown.stdout, "\n") {
		if strings.HasPrefix(ln, "{") {
			lines = append(lines, ln)
		}
	}
	if len(lines) != len(usage.Events) {
		t.Fatalf("show printed %d events, want %d:\n%s", len(lines), len(usage.Events), shown.stdout)
	}

	fixHandByHand(t, l)
	l.mustRun("incident", "status")
	_, _ = rcv.got()
	rcv.mu.Lock()
	body := rcv.raw[0]
	rcv.mu.Unlock()
	wantLine := lines[1] // fault_resolved, with the example item
	posted := strings.ReplaceAll(body, labtest.Fault, "oom-kill")
	if posted != "["+wantLine+"]" {
		t.Errorf("posted %s\nshow    %s", posted, wantLine)
	}
}

func TestUsage_StatusOnOffAndOverride(t *testing.T) {
	l := newTerminal(t)
	usageTerminalAs(t, false)
	newUsageReceiver(t)

	if r := l.mustRun("usage", "status"); !strings.Contains(r.stdout, "Usage counts: off") || !strings.Contains(r.stdout, usageFile(l, "usage.json")) {
		t.Errorf("fresh status:\n%s", r.stdout)
	}
	l.mustRun("usage", "on")
	if r := l.mustRun("usage", "status"); !strings.Contains(r.stdout, "Usage counts: on") {
		t.Errorf("status after on:\n%s", r.stdout)
	}

	t.Setenv("SNOWOPS_USAGE", "off")
	if r := l.mustRun("usage", "status"); !strings.Contains(r.stdout, "Usage counts: off") || !strings.Contains(r.stdout, "SNOWOPS_USAGE=off") {
		t.Errorf("status with the override:\n%s", r.stdout)
	}
	rcv := newUsageReceiver(t)
	fixHandByHand(t, l)
	l.mustRun("incident", "status")
	if hits, _ := rcv.got(); hits != 0 || fileExists(usageFile(l, "usage-outbox.jsonl")) {
		t.Error("SNOWOPS_USAGE=off did not beat the saved on")
	}
	t.Setenv("SNOWOPS_USAGE", "")

	t.Setenv("SNOWOPS_USAGE_URL", "http://127.0.0.1:1")
	l.mustRun("incident", "inject", labtest.Fault)
	l.remove(faultMarker)
	l.mustRun("incident", "status")
	if !fileExists(usageFile(l, "usage-outbox.jsonl")) {
		t.Fatal("no queued event to delete")
	}
	if r := l.mustRun("usage", "off"); !strings.Contains(r.stdout, "off") {
		t.Errorf("usage off printed %q", r.stdout)
	}
	if fileExists(usageFile(l, "usage-outbox.jsonl")) {
		t.Error("usage off kept the outbox")
	}
	if r := l.mustRun("usage", "status"); !strings.Contains(r.stdout, "Usage counts: off") {
		t.Errorf("status after off:\n%s", r.stdout)
	}
}

func TestUsage_CommandsNeedNoLab(t *testing.T) {
	l := newTerminal(t)
	usageTerminalAs(t, false)
	t.Setenv("SNOWOPS_USAGE_URL", "")
	for _, args := range [][]string{{"usage", "status"}, {"usage", "show"}, {"usage", "on"}, {"usage", "off"}} {
		if r := l.runNoProject(args...); r.err != nil {
			t.Errorf("labctl %s outside a lab: %v\n%s", strings.Join(args, " "), r.err, r.stderr)
		}
	}
}

func TestUsage_DoctorSaysWhetherCountsAreOn(t *testing.T) {
	l := newTerminal(t)
	usageTerminalAs(t, false)
	line := usageDoctorLine
	if got := line(); !strings.Contains(got, "counts are off") {
		t.Errorf("doctor line fresh = %q", got)
	}
	l.mustRun("usage", "on")
	if got := line(); !strings.Contains(got, "counts are on") {
		t.Errorf("doctor line on = %q", got)
	}
	t.Setenv("DO_NOT_TRACK", "1")
	if got := line(); !strings.Contains(got, "DO_NOT_TRACK=1") {
		t.Errorf("doctor line with the override = %q", got)
	}
}

func TestUsage_CatalogItem(t *testing.T) {
	saved := cfg
	t.Cleanup(func() { cfg = saved })
	root := t.TempDir()
	cfg = &config.Config{ProjectRoot: root}
	tests := []struct {
		name, dir, want string
	}{
		{"oom-kill", filepath.Join(root, "incidents", "oom-kill"), "oom-kill"},
		{"oom-kill", filepath.Join(t.TempDir(), "incidents", "oom-kill"), "external"},
		{"oom-kill", root + "-sibling/incidents/oom-kill", "external"},
		{"oom-kill", "", "external"},
	}
	for _, tt := range tests {
		if got := catalogItem(tt.name, tt.dir); got != tt.want {
			t.Errorf("catalogItem(%q, %q) = %q, want %q", tt.name, tt.dir, got, tt.want)
		}
	}
}
