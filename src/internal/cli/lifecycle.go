// SPDX-License-Identifier: Apache-2.0

package cli

import (
	"errors"
	"fmt"
	"io/fs"
	"os"
	"path/filepath"
	"strings"

	"github.com/spf13/cobra"

	"github.com/snowops-oss/snowopslabs/internal/lab"
	"github.com/snowops-oss/snowopslabs/internal/workload"
)

// printMoved tells the user, on stderr, which command replaces the one they
// ran. The old command still runs, so scripts keep working.
func printMoved(cmd *cobra.Command, instead string) {
	fmt.Fprintf(cmd.ErrOrStderr(), "%s is now: %s\n", cmd.CommandPath(), instead)
}

// noticeOnce prints text on stderr the first time it is called for name on this
// lab, then never again. The mark is a file in the lab's state directory.
func noticeOnce(cmd *cobra.Command, name, text string) {
	mark := filepath.Join(cfg.StateDir, "notices", name)
	if _, err := os.Stat(mark); err == nil || !errors.Is(err, fs.ErrNotExist) {
		return
	}
	fmt.Fprintln(cmd.ErrOrStderr(), text)
	// A notice that cannot be marked shows again next time, which is harmless.
	if err := os.MkdirAll(filepath.Dir(mark), 0o755); err == nil {
		_ = os.WriteFile(mark, nil, 0o644)
	}
}

// resetNotice is shown once, to tell a user of the old reset that it changed.
const resetNotice = "reset now keeps your cluster; to delete and rebuild it: labctl reset --rebuild"

// startApps are the apps `labctl start` deploys for its default incident, and
// so the apps a reset keeps.
func startApps() []string {
	if f, err := incEng.Get(defaultStartFault); err == nil {
		return faultApps(f)
	}
	return []string{workload.DefaultApp}
}

// describeReset says what `labctl reset` keeps and what it removes, in words.
func describeReset(cmd *cobra.Command, keep []string, plan []lab.Action, incident string) {
	out := cmd.OutOrStdout()
	fmt.Fprintf(out, "Reset keeps the cluster, the ingress and the %s app, which is what labctl start builds.\n", strings.Join(keep, " and "))
	fmt.Fprintln(out, "Reset removes:")
	if incident != "" {
		fmt.Fprintf(out, "  - the active incident %s (undone first)\n", incident)
	}
	for _, a := range plan {
		fmt.Fprintf(out, "  - %s\n", describeAction(a))
	}
}

// describeAction is one reset step in plain words.
func describeAction(a lab.Action) string {
	switch a.Kind {
	case "traffic-stop":
		return "the traffic generator (stopped)"
	case "scenario-down":
		return "scenario " + a.Target + " (deactivated)"
	case "app-destroy":
		return "the " + a.Target + " app"
	case "platform-uninstall":
		return a.Target + " (a platform component)"
	}
	return a.String()
}

// runReset is `labctl reset`: back to what start builds, keeping the cluster.
func runReset(cmd *cobra.Command, yes bool) error {
	keep := startApps()
	incident := ""
	if a, err := incEng.Active(); err == nil && a != nil && !a.Silent {
		incident = a.Fault
	} else if a != nil {
		incident = "(hidden)"
	}
	return runLabReset(cmd, labResetOptions{
		yes:      yes,
		keepApps: keep,
		intro: func(plan []lab.Action) {
			describeReset(cmd, keep, plan, incident)
		},
		prepare: func() { undoActiveWork(cmd) },
		done:    "\nThe lab is back to what labctl start builds. Run labctl start for a new incident.",
	})
}

// undoActiveWork aborts an active challenge and resolves an active incident
// while the apps they changed are still there, so a kept app is not left
// broken. A failure is reported and the reset goes on.
func undoActiveWork(cmd *cobra.Command) {
	out := cmd.OutOrStdout()
	if active, err := challengeEngine().Active(); err == nil && active != nil {
		if err := challengeAbortCmd().RunE(cmd, nil); err != nil {
			fmt.Fprintf(out, "Warning: could not abort the challenge: %v\n", err)
		}
	}
	if active, err := incEng.Active(); err == nil && active != nil {
		if err := incidentResolveCmd.RunE(cmd, nil); err != nil {
			fmt.Fprintf(out, "Warning: could not undo the incident: %v\n", err)
		}
	}
}
