// SPDX-License-Identifier: Apache-2.0

// Package mcpserver lets an AI assistant coach a learner through the lab's
// incidents over the Model Context Protocol. Each tool runs one labctl
// command, so the assistant gets the rules a terminal has: one incident at a
// time, checks against the live cluster, and hints that are recorded.
//
// No tool applies a fix or shows a solution. The learner does the fixing.
package mcpserver

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"regexp"
	"strings"
	"sync"
	"time"

	"github.com/modelcontextprotocol/go-sdk/mcp"

	"github.com/snowops-oss/snowopslabs/internal/toolchain"
)

// Name is the server's name in an assistant's configuration.
const Name = "snowops-labs"

const (
	// defaultStartWait is how long start_incident waits before it answers that
	// the lab is still being built. Clients give up on a tool call after about
	// a minute, and a first build takes five to ten.
	defaultStartWait = 45 * time.Second
	// callTimeout bounds every other tool: a check or an undo.
	callTimeout = 4 * time.Minute
	// tailLines is how much of a failed command's output an answer carries.
	tailLines = 25
)

// instructions tell the assistant how to behave. Clients put them in the
// model's context when the server connects.
const instructions = `SnowOps Labs breaks a real local Kubernetes lab so the user can practise fixing it. You are their coach, not the fixer.

- Pick an incident with list_incidents, start it with start_incident, then give the user the symptom only.
- Ask what they see and what they would check next. Explain commands and concepts when asked. Let them run the commands and make the change.
- Do not apply the fix yourself, by any tool or shell you have, unless the user plainly asks you to stop coaching and fix it.
- Do not read the files under incidents/<name>/ in the lab folder: solution.md, hints.md and the scripts give the answer away.
- When they are stuck, offer get_hint. Each hint says a little more, and hints are recorded with their result, so ask first.
- After each change they make, call check_incident. Only that check decides whether it is fixed.
- When it is resolved, ask them to say the cause in one sentence, then suggest the next incident.
- reset_incident undoes the incident and counts as giving up. Call it only when they ask.`

// validName is what a fault name looks like. It also keeps a name from being
// read as a flag of labctl.
var validName = regexp.MustCompile(`^[a-z0-9][a-z0-9-]*$`)

// Options configure a Server.
type Options struct {
	// Runner executes labctl.
	Runner toolchain.Runner
	// Labctl is the path of the labctl to run, and Args the global flags every
	// call starts with, such as --project-dir.
	Labctl string
	Args   []string
	// Env is added to the environment of every call.
	Env map[string]string
	// Version is reported to the client.
	Version string
	// StartWait overrides defaultStartWait.
	StartWait time.Duration
}

// Server holds the tools and the lab build one of them may have running.
type Server struct {
	opts Options

	mu    sync.Mutex
	build *build
}

// build is one `labctl start` that may outlive the tool call that began it.
type build struct {
	cancel context.CancelFunc
	done   chan struct{}
	// out and err are set before done is closed.
	out string
	err error
	// told is true once an answer has carried the outcome.
	told bool
}

// New returns a Server. Close it when the client is gone.
func New(opts Options) *Server {
	if opts.StartWait <= 0 {
		opts.StartWait = defaultStartWait
	}
	return &Server{opts: opts}
}

// Run serves one client over t until it disconnects or ctx ends.
func (s *Server) Run(ctx context.Context, t mcp.Transport) error {
	return s.protocol().Run(ctx, t)
}

// Close stops a lab build that is still running and waits for it to end.
// `labctl start` carries on from there the next time.
func (s *Server) Close() {
	s.mu.Lock()
	b := s.build
	s.mu.Unlock()
	if b != nil {
		b.cancel()
		<-b.done
	}
}

func (s *Server) protocol() *mcp.Server {
	srv := mcp.NewServer(
		&mcp.Implementation{Name: Name, Title: "SnowOps Labs", Version: s.opts.Version},
		&mcp.ServerOptions{Instructions: instructions},
	)
	no, yes := false, true

	mcp.AddTool(srv, &mcp.Tool{
		Name:        "list_incidents",
		Title:       "List incidents",
		Description: "List the incidents the lab can start: name, symptom, level and expected minutes, and which one is active. Changes nothing.",
		Annotations: &mcp.ToolAnnotations{ReadOnlyHint: true, OpenWorldHint: &no},
	}, s.listIncidents)

	mcp.AddTool(srv, &mcp.Tool{
		Name:  "start_incident",
		Title: "Start an incident",
		Description: "Break the user's local lab so they can practise fixing it. If there is no lab it first downloads one to ~/snowopslabs, installs the tools that are missing (Docker, k3d, kubectl, helm) and builds it, which takes 5 to 10 minutes: " +
			"the tool then answers that it is still building, and check_incident says when the incident is ready. " +
			"Give a name from list_incidents, or nothing for the first incident a beginner should do. " +
			"With surprise the lab picks one and tells nobody which, for a lab that is already running.",
		Annotations: &mcp.ToolAnnotations{DestructiveHint: &no, IdempotentHint: true, OpenWorldHint: &yes},
	}, s.startIncident)

	mcp.AddTool(srv, &mcp.Tool{
		Name:        "check_incident",
		Title:       "Check the fix",
		Description: "Run the active incident's check against the live cluster and say whether it is resolved. Call it after each change the user makes. A resolved incident is recorded with its time and hints.",
		Annotations: &mcp.ToolAnnotations{DestructiveHint: &no, OpenWorldHint: &no},
	}, s.command("incident", "status"))

	mcp.AddTool(srv, &mcp.Tool{
		Name:        "get_hint",
		Title:       "Reveal the next hint",
		Description: "Reveal the next hint for the active incident. Hints go from a nudge to nearly the answer, and each one is recorded with the result, so ask the user before calling this.",
		Annotations: &mcp.ToolAnnotations{DestructiveHint: &no, OpenWorldHint: &no},
	}, s.command("incident", "hint"))

	mcp.AddTool(srv, &mcp.Tool{
		Name:        "reset_incident",
		Title:       "Undo the incident",
		Description: "Undo the active incident and put the app back without the user fixing it. It is recorded as not solved. Call it only when the user wants to give up or start another incident.",
		Annotations: &mcp.ToolAnnotations{DestructiveHint: &yes, OpenWorldHint: &no},
	}, s.command("incident", "resolve"))

	mcp.AddTool(srv, &mcp.Tool{
		Name:        "lab_status",
		Title:       "Lab status",
		Description: "Say whether the lab's cluster, ingress, platform and apps are healthy. Use it when a command cannot reach the lab, not to look for the cause of an incident. Changes nothing.",
		Annotations: &mcp.ToolAnnotations{ReadOnlyHint: true, OpenWorldHint: &no},
	}, s.command("status"))

	srv.AddPrompt(&mcp.Prompt{
		Name:        "practise",
		Title:       "Practise an incident",
		Description: "Start an incident in your lab and be coached through fixing it.",
		Arguments:   []*mcp.PromptArgument{{Name: "level", Description: "beginner, intermediate or advanced"}},
	}, practisePrompt)
	return srv
}

func practisePrompt(_ context.Context, req *mcp.GetPromptRequest) (*mcp.GetPromptResult, error) {
	text := "Start a SnowOps Labs incident for me"
	if level := req.Params.Arguments["level"]; level != "" {
		text += " at " + level + " level"
	}
	text += " and coach me through it. Give me the symptom, let me do the fixing, and check my work."
	return &mcp.GetPromptResult{Messages: []*mcp.PromptMessage{{Role: "user", Content: &mcp.TextContent{Text: text}}}}, nil
}

// noInput is the input of a tool that takes none.
type noInput struct{}

type listInput struct {
	Level string `json:"level,omitempty" jsonschema:"only this level: beginner, intermediate or advanced"`
}

// Incident is one entry of list_incidents: what a learner may know before
// starting it.
type Incident struct {
	Name    string `json:"name"`
	Title   string `json:"title"`
	Symptom string `json:"symptom,omitempty"`
	Level   string `json:"level,omitempty"`
	Minutes int    `json:"minutes,omitempty"`
	Active  bool   `json:"active"`
}

type listOutput struct {
	Incidents []Incident `json:"incidents"`
}

func (s *Server) listIncidents(ctx context.Context, _ *mcp.CallToolRequest, in listInput) (*mcp.CallToolResult, listOutput, error) {
	args := []string{"incident", "list", "-o", "json"}
	if in.Level != "" {
		args = append(args, "--level="+in.Level)
	}
	ctx, cancel := context.WithTimeout(ctx, callTimeout)
	defer cancel()
	var stdout, stderr bytes.Buffer
	if err := s.labctl(ctx, &stdout, &stderr, args...); err != nil {
		return nil, listOutput{}, failure(err, stderr.String())
	}
	var faults []struct {
		Name        string `json:"name"`
		DisplayName string `json:"displayName"`
		Description string `json:"description"`
		Level       string `json:"level"`
		Minutes     int    `json:"minutes"`
		Active      bool   `json:"active"`
	}
	if err := json.Unmarshal(stdout.Bytes(), &faults); err != nil {
		return nil, listOutput{}, fmt.Errorf("reading labctl's incident list: %w", err)
	}
	out := listOutput{Incidents: make([]Incident, 0, len(faults))}
	for _, f := range faults {
		out.Incidents = append(out.Incidents, Incident{
			Name: f.Name, Title: f.DisplayName, Symptom: f.Description,
			Level: f.Level, Minutes: f.Minutes, Active: f.Active,
		})
	}
	return nil, out, nil
}

type startInput struct {
	Name     string `json:"name,omitempty" jsonschema:"an incident name from list_incidents; empty starts the first one a beginner should do"`
	Surprise bool   `json:"surprise,omitempty" jsonschema:"let the lab pick a random incident and hide which one; needs a running lab"`
}

func (s *Server) startIncident(ctx context.Context, _ *mcp.CallToolRequest, in startInput) (*mcp.CallToolResult, any, error) {
	// The client asked its user before this call, so start does not ask again
	// before it downloads a missing lab.
	args := []string{"start", "--yes"}
	switch {
	case in.Surprise && in.Name != "":
		return nil, nil, errors.New("give a name or surprise, not both")
	case in.Surprise:
		args = []string{"incident", "inject", "--random", "--silent", "--deploy-prereqs"}
	case in.Name != "" && !validName.MatchString(in.Name):
		return nil, nil, fmt.Errorf("%q is not an incident name; list_incidents has the names", in.Name)
	case in.Name != "":
		args = append(args, in.Name)
	}

	b := s.begin(ctx, args)
	wait := time.NewTimer(s.opts.StartWait)
	defer wait.Stop()
	select {
	case <-b.done:
		s.mu.Lock()
		b.told = true
		s.mu.Unlock()
		if b.err != nil {
			return nil, nil, failure(b.err, b.out)
		}
		return text(brief(b.out)), nil, nil
	case <-wait.C:
	case <-ctx.Done(): // the client stopped waiting; the build goes on
	}
	return text("The lab is still being built. A first build takes 5 to 10 minutes, and the app is broken at the end of it. " +
		"Keep this assistant open. Call check_incident in a minute or two: it says when the incident is ready."), nil, nil
}

// begin runs labctl with args in the background, or returns the build that is
// already running.
func (s *Server) begin(ctx context.Context, args []string) *build {
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.build != nil && !s.build.finished() {
		return s.build
	}
	// The build outlives the tool call, which a client gives up on long before
	// a first lab is up. Close ends it.
	ctx, cancel := context.WithCancel(context.WithoutCancel(ctx))
	b := &build{cancel: cancel, done: make(chan struct{})}
	s.build = b
	go func() {
		defer close(b.done)
		defer cancel()
		var out bytes.Buffer
		b.err = s.labctl(ctx, &out, &out, args...)
		b.out = out.String()
	}()
	return b
}

func (b *build) finished() bool {
	select {
	case <-b.done:
		return true
	default:
		return false
	}
}

// command returns the handler of a tool that runs one labctl command and
// answers with what it printed.
func (s *Server) command(args ...string) mcp.ToolHandlerFor[noInput, any] {
	return func(ctx context.Context, _ *mcp.CallToolRequest, _ noInput) (*mcp.CallToolResult, any, error) {
		if msg, err := s.buildNews(); err != nil || msg != "" {
			return text(msg), nil, err
		}
		ctx, cancel := context.WithTimeout(ctx, callTimeout)
		defer cancel()
		var out bytes.Buffer
		if err := s.labctl(ctx, &out, &out, args...); err != nil {
			return nil, nil, failure(err, out.String())
		}
		return text(out.String()), nil, nil
	}
}

// buildNews is what a tool that needs the lab answers instead of running: that
// the lab is still being built, or, once, why a build nobody waited for failed.
func (s *Server) buildNews() (string, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	b := s.build
	switch {
	case b == nil || b.told:
		return "", nil
	case !b.finished():
		return "The lab is still being built, so there is no incident yet. Try again in a minute.", nil
	}
	b.told = true
	if b.err != nil {
		return "", fmt.Errorf("the lab build stopped before the incident was ready:\n%w", failure(b.err, b.out))
	}
	return "", nil
}

func (s *Server) labctl(ctx context.Context, stdout, stderr *bytes.Buffer, args ...string) error {
	_, err := s.opts.Runner.Run(ctx, toolchain.Command{
		Path: s.opts.Labctl, Args: append(append([]string{}, s.opts.Args...), args...),
		Env: s.opts.Env, Stdout: stdout, Stderr: stderr,
	})
	return err
}

// brief cuts a start's output to its ending: the incident's description. A
// surprise has none, so its output is returned whole.
func brief(out string) string {
	if _, after, ok := strings.Cut(out, "Your first incident:"); ok {
		return "The incident is active:" + after
	}
	return out
}

// failure is the error an assistant reads: the end of what labctl printed,
// which says what to do next, or the error itself when it printed nothing.
func failure(err error, output string) error {
	if errors.Is(err, context.DeadlineExceeded) {
		return fmt.Errorf("labctl took longer than %s. Run it in a terminal to see why: %w", callTimeout, err)
	}
	if output = strings.TrimSpace(output); output == "" {
		return err
	}
	lines := strings.Split(output, "\n")
	return errors.New(strings.Join(lines[max(0, len(lines)-tailLines):], "\n"))
}

func text(s string) *mcp.CallToolResult {
	return &mcp.CallToolResult{Content: []mcp.Content{&mcp.TextContent{Text: strings.TrimSpace(s)}}}
}
