// SPDX-License-Identifier: Apache-2.0

package mcpserver

import (
	"os"
	"os/exec"
	"strings"
	"testing"
	"time"

	"github.com/modelcontextprotocol/go-sdk/mcp"
)

// TestLive_AnAssistantPlaysOneIncident drives an installed labctl over its
// real standard input and output, against a real lab. It breaks and restores
// that lab, so it runs only where SNOWOPS_LIVE_LABCTL names the labctl to use.
func TestLive_AnAssistantPlaysOneIncident(t *testing.T) {
	labctl := os.Getenv("SNOWOPS_LIVE_LABCTL")
	if labctl == "" {
		t.Skip("SNOWOPS_LIVE_LABCTL is not set")
	}
	cmd := exec.CommandContext(t.Context(), labctl, "mcp")
	cmd.Stderr = os.Stderr
	session, err := mcp.NewClient(&mcp.Implementation{Name: "live-test"}, nil).
		Connect(t.Context(), &mcp.CommandTransport{Command: cmd}, nil)
	if err != nil {
		t.Fatal(err)
	}
	defer func() { _ = session.Close() }()

	call := func(tool string) string {
		t.Helper()
		res, err := session.CallTool(t.Context(), &mcp.CallToolParams{Name: tool})
		if err != nil {
			t.Fatalf("%s: %v", tool, err)
		}
		var out strings.Builder
		for _, c := range res.Content {
			if c, ok := c.(*mcp.TextContent); ok {
				out.WriteString(c.Text)
			}
		}
		t.Logf("%s:\n%s", tool, out.String())
		if res.IsError {
			t.Fatalf("%s answered with an error", tool)
		}
		return out.String()
	}

	call("start_incident")
	answer := call("check_incident")
	for deadline := time.Now().Add(15 * time.Minute); strings.Contains(answer, "still being built"); answer = call("check_incident") {
		if time.Now().After(deadline) {
			t.Fatal("the incident was not ready after 15 minutes")
		}
		time.Sleep(15 * time.Second)
	}
	if !strings.Contains(answer, "NOT RESOLVED") {
		t.Error("the incident does not read as unresolved right after it started")
	}
	if call("get_hint") == "" {
		t.Error("no hint")
	}
	call("reset_incident")
	if answer := call("check_incident"); !strings.Contains(answer, "No incident") {
		t.Error("an incident is still active after the reset")
	}
	call("lab_status")
}
