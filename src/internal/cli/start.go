// SPDX-License-Identifier: Apache-2.0

package cli

import (
	"errors"
	"fmt"
	"io"

	"github.com/spf13/cobra"

	"github.com/snowops-oss/snowopslabs/internal/incident"
	"github.com/snowops-oss/snowopslabs/internal/k8s"
)

// defaultStartFault is the first incident `labctl start` gives a learner.
const defaultStartFault = "crashloop-bad-config"

// startFull is --full: also install metrics and Grafana.
var startFull bool

// startSteps is how many numbered steps `labctl start` prints.
const startSteps = 4

var startCmd = &cobra.Command{
	Use:   "start [fault]",
	Short: "Build a lab and get your first incident",
	Long: `One command, no choices: from nothing to a first broken app to fix.

It builds a small lab if there is none (the cluster and ingress); scenarios add
what they need. Then it deploys the app the incident needs, breaks it, and tells
you where to begin. Every step is safe to re-run: a running lab is kept, and an incident that
is already active is not injected twice.

With --full the lab also gets metrics and Grafana, which is a bigger lab (about
2 GB more memory) and takes longer to start.

With no lab on this machine it first offers to download one to ~/snowopslabs
(labctl get); --yes downloads it without asking.

The incident defaults to crashloop-bad-config. See the others with
'labctl incident list'.`,
	Example: `  labctl start
  labctl start oom-kill
  labctl start --full
  labctl start --yes`,
	Args: cobra.MaximumNArgs(1),
	RunE: func(cmd *cobra.Command, args []string) error {
		name := defaultStartFault
		if len(args) == 1 {
			name = args[0]
		}
		return runStart(cmd, name)
	},
}

// runStart is `labctl start`. An unknown fault fails before anything touches
// the cluster.
func runStart(cmd *cobra.Command, name string) (err error) {
	f, err := incEng.Get(name)
	if err != nil {
		return err
	}
	ctx, out := cmd.Context(), cmd.OutOrStdout()
	marker, err := markStart(ctx, cfg.StateDir)
	if err != nil {
		return err
	}
	defer func() { marker.end(err == nil) }()

	// runInit gets no args: init's would name platform targets.
	startStep(out, 1, "The lab")
	if k8s.Reachable(ctx) == nil && !startFull {
		fmt.Fprintln(out, "The lab is already running.")
	} else if err := runInit(cmd, nil, !startFull); err != nil {
		return err
	}

	startStep(out, 2, "The apps")
	if err := prepareFault(ctx, out, f, true); err != nil {
		return err
	}

	startStep(out, 3, "The fault")
	active, err := incEng.Active()
	if err != nil {
		return err
	}
	switch {
	case active != nil && active.Fault == f.Name && !active.Silent:
		fmt.Fprintf(out, "%s is already active, so it is not injected again.\n", f.Name)
	case active != nil:
		return activeIncidentError(active)
	default:
		if err := injectFault(cmd, f, false, false); err != nil {
			return err
		}
	}

	startStep(out, 4, "Your brief")
	printStartBrief(out, f)
	afterInit(cmd)
	return nil
}

// startStep prints the numbered header of one step.
func startStep(out io.Writer, n int, title string) {
	fmt.Fprintf(out, "\nStep %d of %d: %s\n", n, startSteps, title)
}

// activeIncidentError is the error for a different incident being active: it
// names the incident (unless it was injected silently) and says to resolve it.
func activeIncidentError(a *incident.Active) error {
	if a.Silent {
		return errors.New("another incident is active (injected silently, so it is not named).\nRun 'labctl incident resolve' first, then 'labctl start' again")
	}
	return fmt.Errorf("another incident is active: %s.\nRun 'labctl incident resolve' first, then 'labctl start' again", a.Fault)
}

// printStartBrief is the ending of `labctl start`: what is broken and the four
// commands that help. f's name and description are already filled in.
func printStartBrief(out io.Writer, f *incident.Fault) {
	fmt.Fprintf(out, "\nYour first incident: %s\n", f.DisplayName)
	fmt.Fprintf(out, "  %s\n", f.Description)
	fmt.Fprint(out, `
Find out why and fix it, with kubectl, the way you would at work.
  labctl incident hint      a hint when you are stuck (they get more specific)
  labctl incident status    checks whether your fix worked
  labctl ui                 the same incident in your browser, with the guide
  labctl incident resolve   gives up and puts the app back

When incident status says resolved, it shows what to try next.
`)
}

func init() {
	startCmd.Flags().BoolVar(&startFull, "full", false, "also install metrics and Grafana (a bigger lab)")
	rootCmd.AddCommand(startCmd)
}
