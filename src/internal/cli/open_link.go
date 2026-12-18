// SPDX-License-Identifier: Apache-2.0

package cli

import (
	"bufio"
	"context"
	"errors"
	"fmt"
	"net/url"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"runtime"
	"strings"
	"time"

	"github.com/spf13/cobra"

	"github.com/snowops-oss/snowopslabs/internal/config"
	"github.com/snowops-oss/snowopslabs/internal/incident"
)

// linkFault is the form a fault name must have to come from a link: lowercase
// letters, digits and inner hyphens, so it can never carry a path or a flag.
var linkFault = regexp.MustCompile(`^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?$`)

// errLinkCancelled is returned when the learner does not press Enter.
var errLinkCancelled = errors.New("cancelled: nothing was started")

// hostGOOS is the operating system `open-link --new-window` checks for.
var hostGOOS = runtime.GOOS

// openCommandFile opens a .command file, which macOS runs in a new Terminal
// window. `open` returns as soon as Terminal has the file.
var openCommandFile = func(ctx context.Context, path string) error {
	ctx, cancel := context.WithTimeout(ctx, 30*time.Second)
	defer cancel()
	out, err := exec.CommandContext(ctx, "open", path).CombinedOutput() //nolint:gosec // path is the .command file labctl just wrote
	if err != nil {
		return fmt.Errorf("opening %s in Terminal: %w: %s", path, err, strings.TrimSpace(string(out)))
	}
	return nil
}

func openLinkCmd() *cobra.Command {
	var newWindow bool
	cmd := &cobra.Command{
		Use:   "open-link <url>",
		Short: "Run a snowops:// link from a website, once you confirm it",
		Long: `Run a lab link from a web page: snowops://start/<fault> runs 'labctl start <fault>'.

install.sh registers labctl as the handler for snowops:// links, so your
browser asks before it opens one. labctl then shows the command the link asks
for and waits for Enter before it runs anything. A link can only name a fault
in your lab's catalog; anything else is refused.

On macOS the link arrives through a small app install.sh builds, which runs
'labctl open-link --new-window <url>' to open a Terminal window.`,
		Example: `  labctl open-link snowops://start/oom-kill`,
		Args:    cobra.ExactArgs(1),
		RunE: func(cmd *cobra.Command, args []string) error {
			if newWindow {
				return openLinkInNewWindow(cmd.Context(), args[0])
			}
			return runOpenLink(cmd, args[0])
		},
	}
	cmd.Flags().BoolVar(&newWindow, "new-window", false, "check the link, then run it in a new Terminal window (macOS)")
	return cmd
}

// parseLink returns the fault a snowops://start/<fault> link names. Anything
// else in the URL (a query, a fragment, a port, another path) is refused.
func parseLink(raw string) (string, error) {
	notALink := fmt.Errorf("%q is not a lab link: a lab link looks like snowops://start/<fault>", raw)
	u, err := url.Parse(raw)
	if err != nil || u.Scheme != "snowops" || u.Host != "start" || u.User != nil || u.Opaque != "" ||
		u.RawQuery != "" || u.ForceQuery || u.Fragment != "" {
		return "", notALink
	}
	name := strings.TrimSuffix(strings.TrimPrefix(u.Path, "/"), "/")
	if !linkFault.MatchString(name) {
		return "", notALink
	}
	return name, nil
}

// linkedFault parses the link and finds its fault in the catalog.
func linkedFault(raw string) (*incident.Fault, error) {
	name, err := parseLink(raw)
	if err != nil {
		return nil, err
	}
	return incEng.Get(name)
}

// runOpenLink shows what the link runs, waits for Enter, then runs
// `labctl start` for its fault. It waits for Enter again at the end, so the
// window a link opened stays readable.
func runOpenLink(cmd *cobra.Command, raw string) error {
	f, err := linkedFault(raw)
	if err != nil {
		return err
	}
	out, in := cmd.OutOrStdout(), bufio.NewReader(cmd.InOrStdin())
	fmt.Fprintf(out, `A link asks to start an incident in your lab:
  %s (%s)

It runs: labctl start %s
That builds a lab if none is running, deploys the app, and breaks it for you to fix.

Press Enter to start, or close this window to cancel.
`, f.DisplayName, f.Name, f.Name)
	if _, err := in.ReadString('\n'); err != nil {
		return errLinkCancelled
	}
	startErr := runStart(cmd, f.Name)
	fmt.Fprintln(out, "\nPress Enter to close this window.")
	_, _ = in.ReadString('\n') // any key or EOF ends the wait
	return startErr
}

// openLinkInNewWindow checks the link, writes a .command file that runs
// `labctl open-link` for it, and opens that file in Terminal. The file holds
// only labctl's own path and a link rebuilt from the checked fault name.
func openLinkInNewWindow(ctx context.Context, raw string) error {
	if hostGOOS != "darwin" {
		return errors.New("--new-window opens a Terminal window and only works on macOS: run 'labctl open-link <url>' in a terminal instead")
	}
	f, err := linkedFault(raw)
	if err != nil {
		return err
	}
	exe, err := os.Executable()
	if err != nil {
		return fmt.Errorf("finding labctl's own path: %w; reinstall with ./install.sh", err)
	}
	home, err := config.Home()
	if err != nil {
		return err
	}
	path, err := writeLinkCommand(home, exe, f.Name)
	if err != nil {
		return err
	}
	return openCommandFile(ctx, path)
}

// writeLinkCommand writes <home>/link/start.command, a script that runs
// `<exe> open-link snowops://start/<name>`, readable only by the user.
func writeLinkCommand(home, exe, name string) (string, error) {
	dir := filepath.Join(home, "link")
	if err := os.MkdirAll(dir, 0o700); err != nil {
		return "", fmt.Errorf("creating %s: %w", dir, err)
	}
	path := filepath.Join(dir, "start.command")
	script := "#!/bin/sh\nexec " + shellQuote(exe) + " open-link " + shellQuote("snowops://start/"+name) + "\n"
	if err := os.WriteFile(path, []byte(script), 0o700); err != nil {
		return "", fmt.Errorf("writing %s: %w", path, err)
	}
	if err := os.Chmod(path, 0o700); err != nil {
		return "", fmt.Errorf("making %s executable: %w", path, err)
	}
	return path, nil
}

// shellQuote quotes s as one POSIX shell word.
func shellQuote(s string) string {
	return "'" + strings.ReplaceAll(s, "'", `'\''`) + "'"
}

func init() {
	rootCmd.AddCommand(openLinkCmd())
}
