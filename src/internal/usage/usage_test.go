// SPDX-License-Identifier: Apache-2.0

package usage

import (
	"encoding/json"
	"io"
	"net/http"
	"net/http/httptest"
	"os"
	"strings"
	"sync"
	"testing"
	"time"
)

// receiver is a stand-in for the maintainers' endpoint.
type receiver struct {
	mu     sync.Mutex
	bodies []string
	types  []string
	hits   int
}

func (r *receiver) handler(status int, delay time.Duration) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, req *http.Request) {
		data, _ := io.ReadAll(req.Body)
		r.mu.Lock()
		r.hits++
		r.bodies = append(r.bodies, string(data))
		r.types = append(r.types, req.Header.Get("Content-Type"))
		r.mu.Unlock()
		time.Sleep(delay)
		w.WriteHeader(status)
	})
}

func (r *receiver) count() int {
	r.mu.Lock()
	defer r.mu.Unlock()
	return r.hits
}

// newClient is a Client over a temp home with a controlled environment, a
// fixed day and a fake terminal.
func newClient(t *testing.T, env map[string]string) *Client {
	t.Helper()
	c := New(t.TempDir(), "1.13.0", "k3d")
	c.LookupEnv = func(k string) (string, bool) { v, ok := env[k]; return v, ok }
	c.Now = func() time.Time { return time.Date(2026, 12, 16, 23, 59, 0, 0, time.UTC) }
	c.Terminal = func() bool { return true }
	c.GOOS, c.GOARCH = "linux", "arm64"
	return c
}

func outboxLines(t *testing.T, c *Client) []string {
	t.Helper()
	data, err := os.ReadFile(c.OutboxPath())
	if err != nil {
		return nil
	}
	return strings.Split(strings.TrimSpace(string(data)), "\n")
}

func TestOffByDefaultRecordsAndConnectsToNothing(t *testing.T) {
	rcv := &receiver{}
	srv := httptest.NewServer(rcv.handler(http.StatusAccepted, 0))
	defer srv.Close()
	c := newClient(t, map[string]string{EnvURL: srv.URL})

	c.Record(FaultResolved, "oom-kill")
	c.Flush()

	if c.Enabled() {
		t.Error("a fresh machine has counts on, want off")
	}
	if _, err := os.Stat(c.OutboxPath()); err == nil {
		t.Error("an outbox exists with counts off")
	}
	if n := rcv.count(); n != 0 {
		t.Errorf("receiver got %d requests with counts off, want 0", n)
	}
}

func TestAskGates(t *testing.T) {
	tests := []struct {
		name     string
		env      map[string]string
		terminal bool
		saved    *Setting
	}{
		{"no terminal", nil, false, nil},
		{"CI set", map[string]string{EnvCI: "true"}, true, nil},
		{"DO_NOT_TRACK", map[string]string{EnvDoNotTrack: "1"}, true, nil},
		{"SNOWOPS_USAGE off", map[string]string{EnvOff: "off"}, true, nil},
		{"asked before", nil, true, &Setting{Asked: true}},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			c := newClient(t, tt.env)
			c.Terminal = func() bool { return tt.terminal }
			if tt.saved != nil {
				if err := c.save(*tt.saved); err != nil {
					t.Fatal(err)
				}
			}
			before, _ := os.ReadFile(c.SettingPath())
			var out strings.Builder
			if c.Ask(strings.NewReader("y\n"), &out) {
				t.Error("asked, want no question")
			}
			if out.Len() != 0 {
				t.Errorf("printed %q, want nothing", out.String())
			}
			if c.Enabled() {
				t.Error("counts are on, want off")
			}
			after, _ := os.ReadFile(c.SettingPath())
			if string(before) != string(after) {
				t.Errorf("setting changed from %q to %q", before, after)
			}
		})
	}
}

func TestAskAnswers(t *testing.T) {
	tests := []struct {
		input string
		on    bool
	}{
		{"y\n", true}, {"yes\n", true}, {"YES\n", true}, {" Y \n", true},
		{"\n", false}, {"n\n", false}, {"maybe\n", false}, {"yep\n", false}, {"", false}, {"y", true},
	}
	for _, tt := range tests {
		t.Run(strings.TrimSpace(tt.input), func(t *testing.T) {
			c := newClient(t, nil)
			var out strings.Builder
			if !c.Ask(strings.NewReader(tt.input), &out) {
				t.Fatal("did not ask in a terminal")
			}
			if !strings.Contains(out.String(), Prompt) {
				t.Errorf("prompt text missing from %q", out.String())
			}
			if got := c.Enabled(); got != tt.on {
				t.Errorf("enabled = %v after %q, want %v", got, tt.input, tt.on)
			}
			if !c.Load().Asked {
				t.Error("the answer was not saved")
			}
			if c.Ask(strings.NewReader("y\n"), io.Discard) {
				t.Error("asked a second time")
			}
		})
	}
}

func TestPromptText(t *testing.T) {
	want := "Send anonymous usage counts to the SnowOps Labs maintainers? They show\n" +
		"which first steps work and where people get stuck. See what is sent with\n" +
		"`labctl usage show`. [y/N]"
	if Prompt != want {
		t.Errorf("prompt differs from the RFC:\n%s", Prompt)
	}
}

func TestOverridesBeatSavedOn(t *testing.T) {
	for _, env := range []map[string]string{{EnvOff: "off"}, {EnvOff: "OFF"}, {EnvDoNotTrack: "1"}} {
		rcv := &receiver{}
		srv := httptest.NewServer(rcv.handler(http.StatusAccepted, 0))
		env[EnvURL] = srv.URL
		c := newClient(t, env)
		if err := c.Set(true); err != nil {
			t.Fatal(err)
		}
		c.Record(ModulePassed, "init-cluster")
		c.Flush()
		if c.Enabled() || c.Override() == "" {
			t.Errorf("%v: counts still on", env)
		}
		if !c.Load().Enabled {
			t.Errorf("%v: the override changed the saved setting", env)
		}
		if _, err := os.Stat(c.OutboxPath()); err == nil || rcv.count() != 0 {
			t.Errorf("%v: recorded or sent under an override", env)
		}
		srv.Close()
	}
}

func TestSetOffDeletesOutbox(t *testing.T) {
	c := newClient(t, map[string]string{EnvURL: "http://127.0.0.1:1"})
	if err := c.Set(true); err != nil {
		t.Fatal(err)
	}
	c.Record(FaultResolved, "oom-kill")
	if len(outboxLines(t, c)) != 1 {
		t.Fatal("the event was not queued")
	}
	if err := c.Set(false); err != nil {
		t.Fatal(err)
	}
	if _, err := os.Stat(c.OutboxPath()); err == nil {
		t.Error("the outbox survived usage off")
	}
	if c.Enabled() {
		t.Error("counts are still on")
	}
}

func TestPostedBodyMatchesPreviewByteForByte(t *testing.T) {
	rcv := &receiver{}
	srv := httptest.NewServer(rcv.handler(http.StatusAccepted, 0))
	defer srv.Close()
	c := newClient(t, map[string]string{EnvURL: srv.URL})
	if err := c.Set(true); err != nil {
		t.Fatal(err)
	}

	want := []string{
		string(Line(c.Preview(InitSucceeded, ""))),
		string(Line(c.Preview(FaultResolved, "oom-kill"))),
	}
	c.Record(InitSucceeded, "")
	c.Record(FaultResolved, "oom-kill")
	c.Flush()

	if rcv.count() != 1 {
		t.Fatalf("receiver got %d requests, want 1", rcv.count())
	}
	if got := "[" + strings.Join(want, ",") + "]"; rcv.bodies[0] != got {
		t.Errorf("posted %s, preview said %s", rcv.bodies[0], got)
	}
	if rcv.types[0] != "application/json" {
		t.Errorf("content type %q", rcv.types[0])
	}
	if _, err := os.Stat(c.OutboxPath()); err == nil {
		t.Error("acknowledged events stayed in the outbox")
	}

	var events []map[string]any
	if err := json.Unmarshal([]byte(rcv.bodies[0]), &events); err != nil {
		t.Fatal(err)
	}
	if _, has := events[0]["item"]; has {
		t.Error("init_succeeded carries an item")
	}
	if events[1]["item"] != "oom-kill" || events[1]["day"] != "2026-12-16" || events[1]["first"] != true {
		t.Errorf("fault_resolved payload: %v", events[1])
	}
	if len(events[1]) != 8 {
		t.Errorf("fault_resolved has %d fields, want the 8 in the RFC", len(events[1]))
	}
}

func TestFirstIsPerEventAndFlipsAfterRecording(t *testing.T) {
	c := newClient(t, map[string]string{EnvURL: "http://127.0.0.1:1"})
	if err := c.Set(true); err != nil {
		t.Fatal(err)
	}
	if !c.Preview(FaultResolved, "a").First {
		t.Fatal("first is false before anything happened")
	}
	c.Record(FaultResolved, "a")
	c.Record(FaultResolved, "b")
	c.Record(ModulePassed, "m")
	lines := outboxLines(t, c)
	for i, firstWant := range []string{`"first":true`, `"first":false`, `"first":true`} {
		if !strings.Contains(lines[i], firstWant) {
			t.Errorf("line %d = %s, want %s", i, lines[i], firstWant)
		}
	}
}

func TestFailuresKeepTheOutbox(t *testing.T) {
	tests := []struct {
		name   string
		status int
		delay  time.Duration
		down   bool
	}{
		{"receiver down", 0, 0, true},
		{"slow past the deadline", http.StatusAccepted, Deadline + time.Second, false},
		{"server error", http.StatusInternalServerError, 0, false},
		{"refused", http.StatusBadRequest, 0, false},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			rcv := &receiver{}
			srv := httptest.NewServer(rcv.handler(tt.status, tt.delay))
			url := srv.URL
			if tt.down {
				srv.Close()
			} else {
				defer srv.Close()
			}
			c := newClient(t, map[string]string{EnvURL: url})
			if err := c.Set(true); err != nil {
				t.Fatal(err)
			}
			c.Record(FaultResolved, "oom-kill")

			start := time.Now()
			c.Flush()
			if took := time.Since(start); took > 2*Deadline {
				t.Errorf("Flush took %s, want about %s at most", took, Deadline)
			}
			if got := len(outboxLines(t, c)); got != 1 {
				t.Errorf("outbox has %d lines, want the 1 unsent event", got)
			}
		})
	}
}

func TestADistantReceiverGetsTheEvent(t *testing.T) {
	rcv := &receiver{}
	srv := httptest.NewServer(rcv.handler(http.StatusAccepted, 800*time.Millisecond))
	defer srv.Close()
	c := newClient(t, map[string]string{EnvURL: srv.URL})
	if err := c.Set(true); err != nil {
		t.Fatal(err)
	}
	c.Record(FaultResolved, "oom-kill")
	c.Flush()

	if n := len(outboxLines(t, c)); n != 0 {
		t.Errorf("outbox has %d lines after an answer in 800ms, want 0", n)
	}
}

func TestEventsTheReceiverRefusesAreDropped(t *testing.T) {
	line := func(day string) string {
		return `{"event":"init_succeeded","first":true,"version":"1.13.0","os":"linux","arch":"arm64","profile":"k3d","day":"` + day + `"}`
	}
	tests := []struct {
		name string
		kept string
		want int
	}{
		{"two days old is sent", line("2026-12-14"), 2},
		{"three days old is dropped", line("2026-12-13"), 1},
		{"last month is dropped", line("2026-11-30"), 1},
		{"a cut-off line is dropped", `{"event":"init_suc`, 1},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			rcv := &receiver{}
			srv := httptest.NewServer(rcv.handler(http.StatusAccepted, 0))
			defer srv.Close()
			c := newClient(t, map[string]string{EnvURL: srv.URL}) // the day is 2026-12-16
			if err := c.Set(true); err != nil {
				t.Fatal(err)
			}
			if err := os.WriteFile(c.OutboxPath(), []byte(tt.kept+"\n"), 0o600); err != nil {
				t.Fatal(err)
			}
			c.Record(FaultResolved, "oom-kill")
			c.Flush()

			var events []Payload
			if err := json.Unmarshal([]byte(rcv.bodies[0]), &events); err != nil {
				t.Fatalf("posted %s: %v", rcv.bodies[0], err)
			}
			if len(events) != tt.want || events[len(events)-1].Event != FaultResolved {
				t.Errorf("posted %s, want %d events ending with the new one", rcv.bodies[0], tt.want)
			}
		})
	}
}

func TestKeptEventsGoOutWithTheNextOne(t *testing.T) {
	rcv := &receiver{}
	status := http.StatusInternalServerError
	var mu sync.Mutex
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		data, _ := io.ReadAll(r.Body)
		mu.Lock()
		defer mu.Unlock()
		rcv.bodies = append(rcv.bodies, string(data))
		w.WriteHeader(status)
	}))
	defer srv.Close()
	c := newClient(t, map[string]string{EnvURL: srv.URL})
	if err := c.Set(true); err != nil {
		t.Fatal(err)
	}
	c.Record(FaultResolved, "one")
	c.Flush()
	mu.Lock()
	status = http.StatusAccepted
	mu.Unlock()
	c.Record(ModulePassed, "two")
	c.Flush()

	if got := rcv.bodies[len(rcv.bodies)-1]; strings.Count(got, `"event"`) != 2 {
		t.Errorf("second post %s, want both events", got)
	}
	if len(outboxLines(t, c)) != 0 {
		t.Error("outbox not emptied after an acknowledgement")
	}
}

func TestOutboxKeepsTheNewest100(t *testing.T) {
	c := newClient(t, map[string]string{EnvURL: "http://127.0.0.1:1"})
	if err := c.Set(true); err != nil {
		t.Fatal(err)
	}
	for i := range MaxOutbox + 5 {
		c.Record(FaultResolved, "item-"+string(rune('a'+i%26))+string(rune('a'+i/26)))
	}
	lines := outboxLines(t, c)
	if len(lines) != MaxOutbox {
		t.Fatalf("outbox has %d lines, want %d", len(lines), MaxOutbox)
	}
	if !strings.Contains(lines[0], "item-fa") { // i = 5
		t.Errorf("oldest kept line %s, want the sixth event", lines[0])
	}
	if !strings.Contains(lines[len(lines)-1], "item-ae") { // i = 104
		t.Errorf("newest line %s", lines[len(lines)-1])
	}
}

func TestEmptyURLSendsNowhere(t *testing.T) {
	c := newClient(t, map[string]string{EnvURL: ""})
	if err := c.Set(true); err != nil {
		t.Fatal(err)
	}
	if c.URL() != "" {
		t.Fatalf("URL = %q", c.URL())
	}
	c.Record(FaultResolved, "oom-kill")
	c.Flush()
	if _, err := os.Stat(c.OutboxPath()); err == nil {
		t.Error("events were queued with nowhere to send them")
	}
	if got := newClient(t, nil).URL(); got != DefaultURL {
		t.Errorf("default URL = %q", got)
	}
}

func TestItem(t *testing.T) {
	tests := []struct {
		name    string
		builtin bool
		want    string
	}{
		{"oom-kill", true, "oom-kill"},
		{"oom-kill", false, External},
		{"My Secret Fault", true, External},
		{"../../etc/passwd", true, External},
		{"", true, External},
		// The receiver takes lowercase letters, digits and dashes only, and
		// rejects a whole batch over one bad item.
		{"fault.v2", true, External},
		{"my_fault", true, External},
	}
	for _, tt := range tests {
		if got := Item(tt.name, tt.builtin); got != tt.want {
			t.Errorf("Item(%q, %v) = %q, want %q", tt.name, tt.builtin, got, tt.want)
		}
	}
}

func TestUnreadableSettingIsOff(t *testing.T) {
	c := newClient(t, nil)
	if err := os.WriteFile(c.SettingPath(), []byte("{not json"), 0o600); err != nil {
		t.Fatal(err)
	}
	if c.Enabled() || c.Load().Asked {
		t.Error("a broken setting file should read as off and not asked")
	}
}
