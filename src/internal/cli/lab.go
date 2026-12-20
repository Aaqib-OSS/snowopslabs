// SPDX-License-Identifier: Apache-2.0

package cli

import (
	"bufio"
	"context"
	"fmt"
	"os"
	"strings"
	"text/tabwriter"
	"time"

	"github.com/snowops-oss/snowopslabs/internal/lab"
	"github.com/spf13/cobra"
)

var labResetYes bool

var labCmd = &cobra.Command{
	Use:   "lab",
	Short: "Save and restore the lab's state",
	Long: `A snapshot records which platform components, apps and scenarios are
active, as a small YAML file in ~/.snowops/state/<cluster>/snapshots/. Restore
installs them again to get back to it. To clear the lab, use 'labctl reset'.`,
}

func labDeps(continueOnError bool) lab.Deps {
	return lab.Deps{
		Exec:            scriptExec,
		Registry:        reg,
		Scenes:          scenes,
		ContinueOnError: continueOnError,
		Progress: func(i, total int, a lab.Action) {
			fmt.Printf("[%d/%d] %s\n", i, total, a)
		},
	}
}

func collectCurrent(name string) (*lab.Snapshot, []string, error) {
	ctx, cancel := context.WithTimeout(context.Background(), 30*time.Second)
	defer cancel()
	snap, warnings, err := lab.Collect(ctx, name, cfg.Profile, cfg.DomainSuffix, cfg.ProjectRoot, reg, scenes)
	return snap, warnings, withClusterAdvice(err)
}

func printSnapshot(s *lab.Snapshot) {
	fmt.Printf("Snapshot:  %s (taken %s)\n", s.Name, s.TakenAt.Format(time.RFC3339))
	fmt.Printf("  profile:   %s\n", s.Profile)
	fmt.Printf("  platform:  %s\n", orNone(s.Platform))
	fmt.Printf("  apps:      %s\n", orNone(s.Apps))
	fmt.Printf("  scenarios: %s\n", orNone(s.Scenarios))
}

func orNone(items []string) string {
	if len(items) == 0 {
		return "(none)"
	}
	return strings.Join(items, ", ")
}

var labSnapshotCmd = &cobra.Command{
	Use:   "snapshot [name]",
	Short: "Save the lab's state under a name",
	Args:  cobra.ExactArgs(1),
	RunE: func(cmd *cobra.Command, args []string) error {
		snap, warnings, err := collectCurrent(args[0])
		if err != nil {
			return err
		}
		for _, w := range warnings {
			fmt.Fprintf(os.Stderr, "Warning: %s\n", w)
		}
		if err := lab.NewStore(cfg.StateDir).Save(snap); err != nil {
			return err
		}
		printSnapshot(snap)
		fmt.Printf("\nSaved. Restore later with: labctl lab restore %s\n", snap.Name)
		return nil
	},
}

var labSnapshotsCmd = &cobra.Command{
	Use:   "snapshots",
	Short: "List saved snapshots",
	RunE: func(cmd *cobra.Command, args []string) error {
		snaps, err := lab.NewStore(cfg.StateDir).List()
		if err != nil {
			return err
		}
		if len(snaps) == 0 {
			fmt.Println("No snapshots. Take one with: labctl lab snapshot <name>")
			return nil
		}
		w := tabwriter.NewWriter(os.Stdout, 0, 0, 3, ' ', 0)
		fmt.Fprintln(w, "NAME\tTAKEN\tPLATFORM\tAPPS\tSCENARIOS")
		for _, s := range snaps {
			fmt.Fprintf(w, "%s\t%s\t%d\t%d\t%d\n",
				s.Name, s.TakenAt.Format("2006-01-02 15:04"), len(s.Platform), len(s.Apps), len(s.Scenarios))
		}
		_ = w.Flush()
		return nil
	},
}

var labRestoreCmd = &cobra.Command{
	Use:   "restore [name]",
	Short: "Return the lab to a saved snapshot",
	Long: `Replays the snapshot through the normal install paths: platform
components (ingress first), then apps, then scenarios. Everything is
idempotent - restoring over a half-converged lab is safe, and already-active
pieces are skipped.`,
	Args: cobra.ExactArgs(1),
	RunE: func(cmd *cobra.Command, args []string) error {
		snap, err := lab.NewStore(cfg.StateDir).Load(args[0])
		if err != nil {
			return err
		}
		printSnapshot(snap)
		plan := lab.RestorePlan(snap)
		if len(plan) == 0 {
			fmt.Println("Snapshot is empty - nothing to restore.")
			return nil
		}
		fmt.Printf("\nRestoring %d steps...\n", len(plan))
		if err := lab.Execute(plan, labDeps(false)); err != nil {
			return err
		}
		fmt.Println("\nRestore complete. Verify scenarios with: labctl scenario verify <name> --watch")
		return nil
	},
}

var labDeleteCmd = &cobra.Command{
	Use:   "delete [name]",
	Short: "Delete a saved snapshot",
	Args:  cobra.ExactArgs(1),
	RunE: func(cmd *cobra.Command, args []string) error {
		if err := lab.NewStore(cfg.StateDir).Delete(args[0]); err != nil {
			return err
		}
		fmt.Fprintf(cmd.OutOrStdout(), "Deleted snapshot %s.\n", args[0])
		return nil
	},
}

var labResetCmd = &cobra.Command{
	Use:    "reset",
	Hidden: true,
	Short:  "Return the lab to its starting state (use reset)",
	Long: `Stops traffic, deactivates every scenario, destroys deployed apps,
and uninstalls platform components (keeping ingress). The cluster itself
stays up. Tip: take a snapshot first - labctl lab snapshot before-reset.`,
	RunE: func(cmd *cobra.Command, args []string) error {
		printMoved(cmd, "labctl reset")
		return runLabReset(cmd, labResetOptions{
			yes:  labResetYes,
			done: "\nLab reset to post-init state.",
		})
	},
}

// labResetOptions shapes a lab reset: `lab reset` removes every app, `reset`
// keeps the apps that `labctl start` builds and says what it keeps first.
type labResetOptions struct {
	yes      bool
	keepApps []string
	// intro prints what the reset keeps and removes, before the plan.
	intro func(plan []lab.Action)
	// prepare runs after the confirmation and before the plan, for work that
	// needs the apps and platform still in place.
	prepare func()
	done    string
}

// runLabReset removes what the lab holds beyond the ingress (and the kept
// apps) after the user confirms, then clears scenario and incident state.
func runLabReset(cmd *cobra.Command, o labResetOptions) error {
	current, warnings, err := collectCurrent("current")
	if err != nil {
		return err
	}
	for _, w := range warnings {
		fmt.Fprintf(os.Stderr, "Warning: %s\n", w)
	}
	plan := lab.ResetPlanKeeping(current.Platform, current.Apps, current.Scenarios, o.keepApps)

	if o.intro != nil {
		o.intro(plan)
	} else {
		fmt.Println("Reset will run:")
		for _, a := range plan {
			fmt.Printf("  - %s\n", a)
		}
	}
	if !o.yes {
		fmt.Print("\nThis tears down the lab (the cluster stays). Type 'yes' to continue: ")
		line, _ := bufio.NewReader(cmd.InOrStdin()).ReadString('\n')
		if strings.TrimSpace(line) != "yes" {
			fmt.Println("Aborted.")
			return nil
		}
	}
	if o.prepare != nil {
		o.prepare()
	}

	// Keep going after a failure; remove as much as possible.
	execErr := lab.Execute(plan, labDeps(true))

	// Clear scenario and incident state even if their teardown failed.
	if cleared := scenes.DeactivateAll(); len(cleared) > 0 {
		fmt.Printf("Deactivated scenarios: %s\n", strings.Join(cleared, ", "))
	}
	if incEng != nil {
		if fault := incEng.ClearActiveState(); fault != "" {
			fmt.Printf("Deactivated incident: %s\n", fault)
		}
	}

	if execErr != nil {
		return execErr
	}
	fmt.Println(o.done)
	return nil
}

func init() {
	labResetCmd.Flags().BoolVar(&labResetYes, "yes", false, "skip the confirmation prompt (non-interactive use)")

	labCmd.AddCommand(labSnapshotCmd)
	labCmd.AddCommand(labSnapshotsCmd)
	labCmd.AddCommand(labRestoreCmd)
	labCmd.AddCommand(labDeleteCmd)
	labCmd.AddCommand(labResetCmd)
	rootCmd.AddCommand(labCmd)
}
