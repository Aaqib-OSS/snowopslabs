// SPDX-License-Identifier: Apache-2.0

package cli

import (
	"context"
	"io"
	"os"
	"path/filepath"
	"slices"
	"strings"

	"github.com/modelcontextprotocol/go-sdk/mcp"
	"github.com/spf13/cobra"

	"github.com/snowops-oss/snowopslabs/internal/mcpserver"
	"github.com/snowops-oss/snowopslabs/internal/toolchain"
)

func mcpCmd() *cobra.Command {
	return &cobra.Command{
		Use:   "mcp",
		Short: "Let your AI assistant coach you through incidents",
		Long: `Serves the lab to an AI assistant over the Model Context Protocol, on standard
input and output. You do not run it yourself: add it to your assistant once and
it starts labctl mcp when it needs it.

  Claude Code     claude mcp add snowops-labs -- labctl mcp
  Cursor, VS Code, Claude Desktop and others: command "labctl", argument "mcp"

The assistant can list incidents, start one, check your fix, reveal a recorded
hint and undo the incident. It has no tool that applies a fix or shows the
solution: you do the fixing, it coaches.`,
		Args: cobra.NoArgs,
		RunE: func(cmd *cobra.Command, _ []string) error {
			return runMCP(cmd.Context(), cmd.InOrStdin(), cmd.OutOrStdout(), toolchain.NewExec(), cmd.Root().Version)
		},
	}
}

// runMCP serves one assistant until it closes in. Only protocol messages may
// reach out, so every labctl command runs as a process of its own.
func runMCP(ctx context.Context, in io.Reader, out io.Writer, runner toolchain.Runner, version string) error {
	labctl := executable()
	opts := mcpserver.Options{
		Runner:  runner,
		Labctl:  labctl,
		Env:     map[string]string{"PATH": toolPath(os.Getenv("PATH"), labctl)},
		Version: strings.TrimPrefix(version, "v"),
	}
	if projectDir != "" {
		opts.Args = []string{"--project-dir", projectDir}
	}
	srv := mcpserver.New(opts)
	defer srv.Close()
	return srv.Run(ctx, &mcp.IOTransport{Reader: io.NopCloser(in), Writer: nopWriteCloser{out}})
}

// toolPath adds the directories docker, kubectl, helm and k3d are installed in
// to a PATH that lacks them. A desktop app starts labctl without the PATH a
// terminal has.
func toolPath(path, labctl string) string {
	dirs := filepath.SplitList(path)
	want := []string{filepath.Dir(labctl)}
	if home, err := os.UserHomeDir(); err == nil {
		want = append(want, filepath.Join(home, ".local", "bin"))
	}
	for _, d := range append(want, "/opt/homebrew/bin", "/usr/local/bin") {
		if !slices.Contains(dirs, d) {
			dirs = append(dirs, d)
		}
	}
	return strings.Join(dirs, string(os.PathListSeparator))
}

// nopWriteCloser keeps the transport from closing standard output.
type nopWriteCloser struct{ io.Writer }

func (nopWriteCloser) Close() error { return nil }

func init() {
	rootCmd.AddCommand(mcpCmd())
}
