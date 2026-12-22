// SPDX-License-Identifier: Apache-2.0

package cli

import (
	"context"
	"errors"
	"io"
	"path/filepath"
	"strings"
	"testing"

	"github.com/modelcontextprotocol/go-sdk/mcp"

	"github.com/snowops-oss/snowopslabs/internal/labtest"
	"github.com/snowops-oss/snowopslabs/internal/toolchain"
)

// terminalRunner runs the commands the server asks for at a test's prompt, in
// place of a labctl process.
type terminalRunner struct {
	l    *terminal
	ran  []cliResult
	path string
}

func (r *terminalRunner) LookPath(name string) (string, error) { return name, nil }

func (r *terminalRunner) Run(ctx context.Context, c toolchain.Command) (toolchain.Result, error) {
	r.path = c.Env["PATH"]
	res := r.l.exec(ctx, c.Args, c.Args[2:]) // without --project-dir <lab>
	r.ran = append(r.ran, res)
	_, _ = io.WriteString(c.Stdout, res.stdout)
	_, _ = io.WriteString(c.Stderr, res.stderr)
	if res.err != nil {
		return toolchain.Result{ExitCode: 1}, &toolchain.ExitError{Command: "labctl", ExitCode: 1}
	}
	return toolchain.Result{}, nil
}

// An assistant's whole session with the real commands: find an incident, start
// it, check, take a hint, check the learner's fix, then undo a second one.
func TestMCP_Journey(t *testing.T) {
	l := newTerminal(t)
	savedDir := projectDir
	projectDir = l.Root
	t.Cleanup(func() { projectDir = savedDir })

	fromClient, toServer := io.Pipe()
	fromServer, toClient := io.Pipe()
	runner := &terminalRunner{l: l}
	served := make(chan error, 1)
	go func() { served <- runMCP(t.Context(), fromClient, toClient, runner, "v1.2.3") }()
	client, err := mcp.NewClient(&mcp.Implementation{Name: "test"}, nil).
		Connect(t.Context(), &mcp.IOTransport{Reader: fromServer, Writer: toServer}, nil)
	if err != nil {
		t.Fatal(err)
	}
	if v := client.InitializeResult().ServerInfo.Version; v != "1.2.3" {
		t.Errorf("the server reports version %q", v)
	}

	ask := func(tool, want string, args map[string]any) {
		t.Helper()
		res, err := client.CallTool(t.Context(), &mcp.CallToolParams{Name: tool, Arguments: args})
		if err != nil {
			t.Fatalf("%s: %v", tool, err)
		}
		got := res.Content[0].(*mcp.TextContent).Text
		if res.IsError || !strings.Contains(got, want) {
			t.Fatalf("%s: error %v, %q; want it to say %q", tool, res.IsError, got, want)
		}
	}
	ask("list_incidents", `"name":"`+labtest.Fault+`","symptom":"demo-app is broken"`, nil)
	ask("start_incident", "The incident is active: Demo fault\n  demo-app is broken", map[string]any{"name": labtest.Fault})
	if !l.exists(faultMarker) {
		t.Fatal("start_incident did not break the lab")
	}
	ask("list_incidents", `"active":true`, nil)
	ask("check_incident", "NOT RESOLVED", nil)
	ask("get_hint", "Hint 1", nil)
	l.remove(faultMarker) // the learner's own fix
	ask("check_incident", "RESOLVED - detection check", nil)
	ask("start_incident", "demo-app is broken", map[string]any{"name": labtest.Fault})
	ask("reset_incident", "resolved via its resolve.sh", nil)
	if l.exists(faultMarker) {
		t.Error("reset_incident left the lab broken")
	}

	_ = toServer.Close()
	if err := <-served; err != nil && !errors.Is(err, io.EOF) {
		t.Errorf("the server ended with %v when the assistant closed", err)
	}
	if !strings.Contains(runner.path, "/usr/local/bin") {
		t.Errorf("PATH = %q lacks the folder Docker is installed in", runner.path)
	}
	l.golden("mcp_journey", runner.ran...)
}

// The command itself: silent, and usable before there is a lab.
func TestMCP_EndsWithItsClient(t *testing.T) {
	l := newTerminal(t)
	if r := l.runNoProject("mcp"); r.err != nil || r.stdout != "" || r.stderr != "" {
		t.Errorf("exit %v, stdout %q, stderr %q; want nothing", r.err, r.stdout, r.stderr)
	}
	if r := l.run("mcp", "extra"); r.exitCode() != 1 || !strings.Contains(r.stderr, `unknown command "extra"`) {
		t.Errorf("an argument: exit %d, %q", r.exitCode(), r.stderr)
	}
}

func TestToolPath(t *testing.T) {
	home := t.TempDir()
	t.Setenv("HOME", home)
	got := toolPath("/usr/bin:/opt/homebrew/bin", "/apps/labctl")
	want := strings.Join([]string{"/usr/bin", "/opt/homebrew/bin", "/apps", filepath.Join(home, ".local", "bin"), "/usr/local/bin"}, ":")
	if got != want {
		t.Errorf("toolPath = %q, want %q", got, want)
	}
}
