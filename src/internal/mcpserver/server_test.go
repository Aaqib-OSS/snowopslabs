// SPDX-License-Identifier: Apache-2.0

package mcpserver

import (
	"context"
	"encoding/json"
	"strings"
	"testing"
	"time"

	"github.com/modelcontextprotocol/go-sdk/mcp"

	"github.com/snowops-oss/snowopslabs/internal/toolchain"
)

// connect serves s to a client in memory, as an assistant would use it.
func connect(t *testing.T, s *Server) *mcp.ClientSession {
	t.Helper()
	server, client := mcp.NewInMemoryTransports()
	ctx, cancel := context.WithCancel(t.Context())
	ended := make(chan struct{})
	go func() {
		defer close(ended)
		_ = s.Run(ctx, server)
	}()
	session, err := mcp.NewClient(&mcp.Implementation{Name: "test"}, nil).Connect(ctx, client, nil)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() {
		_ = session.Close()
		cancel()
		<-ended
		s.Close()
	})
	return session
}

func newServer(f *toolchain.Fake) *Server {
	return New(Options{Runner: f, Labctl: "/bin/labctl", Args: []string{"--project-dir", "/lab"}, Version: "1.2.3", StartWait: 5 * time.Second})
}

// call runs a tool and returns its text and whether it is an error.
func call(t *testing.T, c *mcp.ClientSession, tool string, args map[string]any) (string, bool) {
	t.Helper()
	res, err := c.CallTool(t.Context(), &mcp.CallToolParams{Name: tool, Arguments: args})
	if err != nil {
		t.Fatalf("%s: %v", tool, err)
	}
	var b strings.Builder
	for _, part := range res.Content {
		if txt, ok := part.(*mcp.TextContent); ok {
			b.WriteString(txt.Text)
		}
	}
	return b.String(), res.IsError
}

// lines are the labctl calls so far, as a user would type them.
func lines(f *toolchain.Fake) []string {
	var out []string
	for _, c := range f.Calls() {
		out = append(out, strings.Join(c.Args, " "))
	}
	return out
}

// The assistant is told to coach, and no tool offers the fix or the solution.
func TestServer_CoachesAndNeverFixes(t *testing.T) {
	c := connect(t, newServer(toolchain.NewFake()))
	if got := c.InitializeResult(); got.ServerInfo.Version != "1.2.3" || !strings.Contains(got.Instructions, "You are their coach, not the fixer") {
		t.Errorf("the client is told %+v, %q", got.ServerInfo, got.Instructions)
	}

	tools, err := c.ListTools(t.Context(), nil)
	if err != nil {
		t.Fatal(err)
	}
	readOnly := map[string]bool{}
	for _, tool := range tools.Tools {
		readOnly[tool.Name] = tool.Annotations.ReadOnlyHint
		if tool.Description == "" || tool.Title == "" {
			t.Errorf("%s has no title or description", tool.Name)
		}
	}
	want := map[string]bool{
		"list_incidents": true, "lab_status": true,
		"start_incident": false, "check_incident": false, "get_hint": false, "reset_incident": false,
	}
	if len(readOnly) != len(want) {
		t.Errorf("tools = %v, want exactly %v", readOnly, want)
	}
	for name, ro := range want {
		if got, ok := readOnly[name]; !ok || got != ro {
			t.Errorf("%s: listed %v, read-only %v; want read-only %v", name, ok, got, ro)
		}
	}
}

func TestListIncidents(t *testing.T) {
	f := toolchain.NewFake().WhenArgsContain("incident list", `[
	  {"name":"oom-kill","displayName":"OOM kill","description":"go-api restarts","level":"beginner","minutes":10,"active":true,
	   "references":[{"title":"spoiler"}],"snippets":[{"title":"the fix"}]}]`, 0)
	c := connect(t, newServer(f))

	got, isErr := call(t, c, "list_incidents", map[string]any{"level": "beginner"})
	if isErr {
		t.Fatalf("list_incidents failed: %s", got)
	}
	var out listOutput
	if err := json.Unmarshal([]byte(got), &out); err != nil {
		t.Fatalf("%v in %s", err, got)
	}
	want := Incident{Name: "oom-kill", Title: "OOM kill", Symptom: "go-api restarts", Level: "beginner", Minutes: 10, Active: true}
	if len(out.Incidents) != 1 || out.Incidents[0] != want {
		t.Errorf("incidents = %+v, want %+v", out.Incidents, want)
	}
	if strings.Contains(got, "the fix") || strings.Contains(got, "spoiler") {
		t.Errorf("the list gives the fix away: %s", got)
	}
	if calls := lines(f); len(calls) != 1 || calls[0] != "--project-dir /lab incident list -o json --level=beginner" {
		t.Errorf("ran %q", calls)
	}
}

func TestListIncidents_Failures(t *testing.T) {
	tests := []struct {
		name, stdout, stderr string
		exit                 int
		want                 string
	}{
		{"no lab", "", "Error: could not find your lab. Run: labctl start", 1, "could not find your lab"},
		{"not JSON", "NAME  TRACK", "", 0, "reading labctl's incident list"},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			f := toolchain.NewFake().WhenArgsContainStderr("incident list", tt.stdout, tt.stderr, tt.exit)
			got, isErr := call(t, connect(t, newServer(f)), "list_incidents", nil)
			if !isErr || !strings.Contains(got, tt.want) {
				t.Errorf("error %v, %q; want it to say %q", isErr, got, tt.want)
			}
		})
	}
}

// Each one-command tool runs that command and passes on what it printed,
// including what to do when it failed.
func TestCommandTools(t *testing.T) {
	for tool, command := range map[string]string{
		"check_incident": "incident status",
		"get_hint":       "incident hint",
		"reset_incident": "incident resolve",
		"lab_status":     "status",
	} {
		t.Run(tool, func(t *testing.T) {
			f := toolchain.NewFake().WhenArgsContain(command, "\nit says this\n", 0)
			if got, isErr := call(t, connect(t, newServer(f)), tool, nil); isErr || got != "it says this" {
				t.Errorf("error %v, %q", isErr, got)
			}
			if calls := lines(f); len(calls) != 1 || calls[0] != "--project-dir /lab "+command {
				t.Errorf("ran %q", calls)
			}

			f = toolchain.NewFake().WhenArgsContainStderr(command, "", "Error: the cluster does not answer", 1)
			if got, isErr := call(t, connect(t, newServer(f)), tool, nil); !isErr || !strings.Contains(got, "the cluster does not answer") {
				t.Errorf("failure: error %v, %q", isErr, got)
			}
		})
	}
}

func TestStartIncident(t *testing.T) {
	const started = "Step 1 of 4: The lab\nlots of output\n\nYour first incident: OOM kill\n  go-api restarts\n"
	tests := []struct {
		name        string
		args        map[string]any
		command     string
		out         string
		want, avoid string
	}{
		{"the first one", nil, "start --yes", started, "go-api restarts", "lots of output"},
		{"by name", map[string]any{"name": "oom-kill"}, "start --yes oom-kill", started, "OOM kill", "Step 1"},
		{"a surprise", map[string]any{"surprise": true}, "incident inject --random --silent --deploy-prereqs",
			"An incident has been injected. Good luck.", "Good luck", ""},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			f := toolchain.NewFake().WhenArgsContain(tt.command, tt.out, 0)
			got, isErr := call(t, connect(t, newServer(f)), "start_incident", tt.args)
			if isErr || !strings.Contains(got, tt.want) || (tt.avoid != "" && strings.Contains(got, tt.avoid)) {
				t.Errorf("error %v, %q", isErr, got)
			}
			if calls := lines(f); len(calls) != 1 || calls[0] != "--project-dir /lab "+tt.command {
				t.Errorf("ran %q, want %q", calls, tt.command)
			}
		})
	}
}

// A bad request runs nothing, and a name can never become a flag.
func TestStartIncident_Refused(t *testing.T) {
	for name, args := range map[string]map[string]any{
		"a flag":            {"name": "--project-dir=/tmp"},
		"a path":            {"name": "../oom-kill"},
		"name and surprise": {"name": "oom-kill", "surprise": true},
	} {
		t.Run(name, func(t *testing.T) {
			f := toolchain.NewFake()
			if got, isErr := call(t, connect(t, newServer(f)), "start_incident", args); !isErr {
				t.Errorf("accepted: %q", got)
			}
			if calls := lines(f); len(calls) != 0 {
				t.Errorf("ran %q", calls)
			}
		})
	}
}

func TestStartIncident_FailureShowsTheEndOfTheOutput(t *testing.T) {
	out := strings.Repeat("noise\n", 100) + "Error: another incident is active: dns-broken.\nRun 'labctl incident resolve' first"
	f := toolchain.NewFake().WhenArgsContain("start", out, 1)
	got, isErr := call(t, connect(t, newServer(f)), "start_incident", nil)
	if !isErr || !strings.Contains(got, "another incident is active: dns-broken") || strings.Count(got, "noise") > tailLines {
		t.Errorf("error %v, %q", isErr, got)
	}
}

// A first build outlasts the call: the tool says so, the tools that need the
// lab wait for it, a second start joins it, and Close ends it.
func TestStartIncident_BuildOutlivesTheCall(t *testing.T) {
	f := toolchain.NewFake().WhenArgsContainBlock("start", time.Hour)
	s := newServer(f)
	s.opts.StartWait = 10 * time.Millisecond
	c := connect(t, s)

	for range 2 {
		if got, isErr := call(t, c, "start_incident", nil); isErr || !strings.Contains(got, "still being built") {
			t.Fatalf("error %v, %q", isErr, got)
		}
	}
	if got, isErr := call(t, c, "check_incident", nil); isErr || !strings.Contains(got, "no incident yet") {
		t.Errorf("check during the build: error %v, %q", isErr, got)
	}
	if calls := lines(f); len(calls) != 1 {
		t.Errorf("ran %q, want one start", calls)
	}

	ended := make(chan struct{})
	go func() { defer close(ended); s.Close() }()
	select {
	case <-ended:
	case <-time.After(5 * time.Second):
		t.Fatal("Close did not end the build")
	}
	if got, isErr := call(t, c, "check_incident", nil); !isErr || strings.Contains(got, "still being built") {
		t.Errorf("check after the build was stopped: error %v, %q", isErr, got)
	}
}

// A build that fails after start_incident answered is reported by the next
// call, once, so the assistant does not look for an incident that never came.
func TestStartIncident_LateFailureIsReportedOnce(t *testing.T) {
	f := toolchain.NewFake().WhenArgsContain("start", "Error: docker is too small for the lab", 1).
		WhenArgsContain("incident status", "No incident is active.", 0)
	f.Delay = 300 * time.Millisecond
	s := newServer(f)
	s.opts.StartWait = 10 * time.Millisecond
	c := connect(t, s)
	if got, isErr := call(t, c, "start_incident", nil); isErr || !strings.Contains(got, "still being built") {
		t.Fatalf("start: error %v, %q", isErr, got)
	}
	<-s.build.done
	if got, isErr := call(t, c, "check_incident", nil); !isErr || !strings.Contains(got, "docker is too small") {
		t.Errorf("first check: error %v, %q; want the build's error", isErr, got)
	}
	if got, isErr := call(t, c, "check_incident", nil); isErr || got != "No incident is active." {
		t.Errorf("second check: error %v, %q", isErr, got)
	}
}

func TestCommand_Timeout(t *testing.T) {
	if got := failure(context.DeadlineExceeded, "partial").Error(); !strings.Contains(got, "took longer than 4m0s") {
		t.Errorf("timeout = %q", got)
	}
}

func TestPractisePrompt(t *testing.T) {
	c := connect(t, newServer(toolchain.NewFake()))
	for level, want := range map[string]string{"": "incident for me and coach me", "beginner": "at beginner level and coach me"} {
		res, err := c.GetPrompt(t.Context(), &mcp.GetPromptParams{Name: "practise", Arguments: map[string]string{"level": level}})
		if err != nil {
			t.Fatal(err)
		}
		if got := res.Messages[0].Content.(*mcp.TextContent).Text; !strings.Contains(got, want) {
			t.Errorf("prompt for %q = %q", level, got)
		}
	}
}
