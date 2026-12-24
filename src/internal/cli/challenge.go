// SPDX-License-Identifier: Apache-2.0

package cli

import (
	"errors"
	"fmt"
	"io"
	"path/filepath"
	"slices"
	"strings"
	"time"

	"github.com/snowops-oss/snowopslabs/internal/catalog"

	"github.com/snowops-oss/snowopslabs/internal/challenge"
	chalsvc "github.com/snowops-oss/snowopslabs/internal/service/challenge"
	"github.com/snowops-oss/snowopslabs/internal/usage"
	"github.com/snowops-oss/snowopslabs/pkg/checks"
	schema "github.com/snowops-oss/snowopslabs/pkg/scenario"
	"github.com/spf13/cobra"
)

func challengeCmd() *cobra.Command {
	cmd := &cobra.Command{
		Use:   "challenge",
		Short: "A timed incident, scored",
		Long: `A challenge is an incident with a timer and a score. Your score depends on
how fast you fix it and how many hints you use. Start one with
'labctl challenge start <name>'.`,
	}
	cmd.AddCommand(challengeListCmd())
	cmd.AddCommand(challengeInfoCmd())
	cmd.AddCommand(challengeStartCmd())
	cmd.AddCommand(challengeStatusCmd())
	cmd.AddCommand(challengeHintCmd())
	cmd.AddCommand(challengeSubmitCmd())
	cmd.AddCommand(challengeAbortCmd())
	cmd.AddCommand(challengeHistoryCmd())
	return cmd
}

var errNoActiveChallenge = errors.New("no active challenge - start one with `labctl challenge start <name>`")

func challengeEngine() *challenge.Engine {
	dirs := catalog.KindDirs(contentRoots(), catalog.KindChallenge)
	return challenge.New(
		dirs[0],
		filepath.Join(cfg.StateDir, "challenges"),
		filepath.Join(cfg.StateDir, "history"),
		dirs[1:]...,
	)
}

// challengeGrader sets up, grades and cleans up challenges on the lab this
// process is bound to.
func challengeGrader() *chalsvc.Grader {
	return &chalsvc.Grader{
		Engine:    challengeEngine(),
		Scenarios: scenes,
		Incidents: incEng,
		Config:    cfg,
		Exec:      scriptExec,
	}
}

func challengeListCmd() *cobra.Command {
	var cf catalogFlags
	cmd := &cobra.Command{
		Use:   "list",
		Short: "List challenges",
		RunE: func(cmd *cobra.Command, _ []string) error {
			f, err := cf.filter()
			if err != nil {
				return err
			}
			eng := challengeEngine()
			all, err := eng.Challenges()
			if err != nil {
				return err
			}
			out := cmd.OutOrStdout()
			warnLoadErrors(cmd.ErrOrStderr(), "challenge", eng.LoadErrors())
			if len(all) == 0 {
				fmt.Fprintln(out, "No challenges found.")
				return nil
			}
			cs := schema.Select(all, f)
			if len(cs) == 0 {
				fmt.Fprintln(out, noMatch("challenges", f))
				return nil
			}
			fmt.Fprintf(out, "%-35s %-11s %-13s %-4s %-12s %-8s  %s\n", "CHALLENGE", "TRACK", "LEVEL", "MIN", "CATEGORY", "PAR", "DESCRIPTION")
			fmt.Fprintf(out, "%s\n", strings.Repeat("-", 100))
			for _, c := range cs {
				par := c.ParTime
				if par == "" {
					par = "-"
				}
				fmt.Fprintf(out, "%-35s %-11s %-13s %-4s %-12s %-8s  %s\n",
					c.Name, c.Track, c.Level, minutesCell(c.Minutes), c.Category, par, truncate(c.DisplayName, 50))
			}
			return nil
		},
	}
	cf.add(cmd)
	return cmd
}

func challengeInfoCmd() *cobra.Command {
	return &cobra.Command{
		Use:               "info <name>",
		Short:             "Show what a challenge asks of you",
		Args:              cobra.ExactArgs(1),
		ValidArgsFunction: completeFirstArg(challengeNames),
		RunE: func(cmd *cobra.Command, args []string) error {
			eng := challengeEngine()
			c, err := eng.Load(args[0])
			if err != nil {
				return err
			}
			out := cmd.OutOrStdout()
			fmt.Fprintf(out, "Name:        %s\n", c.Name)
			fmt.Fprintf(out, "Display:     %s\n", c.DisplayName)
			fmt.Fprintf(out, "Category:    %s\n", c.Category)
			printMeta(out, c.Meta)
			fmt.Fprintf(out, "Par time:    %s\n", c.ParTime)
			fmt.Fprintf(out, "Hint cost:   %d%% per hint\n", hintPenaltyValue(c))
			fmt.Fprintf(out, "Setup:       %s\n", setupSummary(c))
			fmt.Fprintf(out, "\n%s\n", c.Description)
			return nil
		},
	}
}

func challengeStartCmd() *cobra.Command {
	var force bool
	var deployPrereqs, yes bool
	cmd := &cobra.Command{
		Use:   "start <name>",
		Short: "Start a challenge and its timer",
		Long: `Sets up the challenge and starts its timer. When the challenge needs
platform components or apps this lab does not have yet, it lists them with the
memory they add and asks before installing them. --yes installs them without
asking. When an incident is already active, it asks before resolving it, and --yes
resolves it without asking. Without a terminal to ask on, it stops and prints the
command to run.`,
		Args:              cobra.ExactArgs(1),
		ValidArgsFunction: completeFirstArg(challengeNames),
		RunE: func(cmd *cobra.Command, args []string) error {
			name := args[0]
			eng := challengeEngine()
			c, err := eng.Load(name)
			if err != nil {
				return err
			}

			// Ask about a run or an incident already under way before any setup
			// work, since the setup cannot start with either one in place.
			if err := clearForChallenge(cmd, eng, name, force, yes || deployPrereqs); err != nil {
				return err
			}

			if err := requireCluster(cmd.Context()); err != nil {
				return err
			}
			if err := preflightTargets(cmd.Context(), c.RequiredTargets()); err != nil {
				return fmt.Errorf("challenge %s cannot start: %w", name, err)
			}
			// The setup breaks a running app, so check it and the platform it
			// needs are there first. Ask before adding what is missing, as
			// scenario up does; --yes adds it without asking.
			platform, apps := challengePlatformPrereqs(c), challengeRequiredApps(c)
			install, err := offerPrereqs(cmd.InOrStdin(), cmd.OutOrStdout(), challengeNeeder(name),
				missingPlatform(cmd.Context(), platform, nil), missingApps(cmd.Context(), apps),
				yes || deployPrereqs, stdinIsTerminal())
			if err != nil {
				return err
			}
			if err := ensurePlatformPrereqs(cmd.Context(), cmd.OutOrStdout(), platform, install); err != nil {
				return err
			}
			if err := ensureAppsDeployed(cmd.Context(), apps, install); err != nil {
				return err
			}

			grader := challengeGrader()
			if err := grader.Setup(c); err != nil {
				// A failed setup may have changed the cluster, and no run is
				// recorded yet for `challenge abort` to clean up, so undo it
				// here.
				if cleanupErr := grader.Cleanup(c); cleanupErr != nil {
					fmt.Fprintf(cmd.OutOrStdout(), "Warning: could not undo the partial setup: %v\n", cleanupErr)
				}
				return fmt.Errorf("setup failed: %w", err)
			}

			run, err := eng.Start(name, force)
			if err != nil {
				return err
			}
			out := cmd.OutOrStdout()
			fmt.Fprintf(out, "Challenge started: %s\n", c.DisplayName)
			fmt.Fprintf(out, "Timer:    started at %s\n", run.StartedAt.Format(time.RFC3339))
			fmt.Fprintf(out, "Par time: %s\n", c.ParTime)
			fmt.Fprintf(out, "\n%s\n\n", c.Description)
			fmt.Fprintf(out, "When you think you've fixed it, run:\n  labctl challenge submit\n")
			return nil
		},
	}
	cmd.Flags().BoolVar(&force, "force", false, "Override an already-active challenge")
	cmd.Flags().BoolVarP(&yes, "yes", "y", false, "add what the challenge needs and resolve an active incident, without asking")
	cmd.Flags().BoolVar(&deployPrereqs, "deploy-prereqs", false, "the same as --yes")
	_ = cmd.Flags().MarkHidden("deploy-prereqs") // only fails for a flag that is not defined
	return cmd
}

// clearForChallenge stops `challenge start` early when a challenge is already
// running, and deals with an active incident, which the challenge's setup
// would otherwise fail on after its slow part. On a terminal it asks before
// resolving the incident, with assumeYes it resolves it, and without a
// terminal it stops and prints the command to run.
func clearForChallenge(cmd *cobra.Command, eng *challenge.Engine, name string, force, assumeYes bool) error {
	if !force {
		running, err := eng.Active()
		if err != nil {
			return err
		}
		if running != nil {
			return fmt.Errorf("challenge %s is already active: finish it with `labctl challenge submit`, give it up with `labctl challenge abort`, or use --force to start %s anyway", running.ChallengeName, name)
		}
	}
	active, err := incEng.Active()
	if err != nil {
		return err
	}
	if active == nil {
		return nil
	}
	named := ""
	if !active.Silent {
		named = " (" + active.Fault + ")"
	}
	n := challengeNeeder(name)
	if !assumeYes {
		if !stdinIsTerminal() {
			return fmt.Errorf("an incident is active%s, and a challenge cannot start over it. Resolve it and start the challenge with:\n  %s", named, n.retry)
		}
		fmt.Fprintf(cmd.OutOrStdout(), "An incident is active%s. Resolve it and start the challenge? [Y/n] ", named)
		if !answeredYes(cmd.InOrStdin()) {
			return fmt.Errorf("%s was not started. Resolve the incident with `labctl incident resolve`, or resolve it and start the challenge with:\n  %s", name, n.retry)
		}
	}
	return resolveActiveIncident(cmd, active)
}

// challengeRequiredApps returns the repo apps a challenge's setup depends on,
// so `start` can check they are deployed. Incident targets that are not repo
// apps, such as namespaces the fault script creates, are left out.
// challengePlatformPrereqs is the platform the challenge's setup scenario or
// fault needs.
func challengePlatformPrereqs(c *challenge.Challenge) []string {
	var out []string
	for _, ref := range c.Setup.All() {
		switch c.Setup.Type {
		case "scenario":
			if s, err := scenes.Get(ref); err == nil {
				out = append(out, s.Prerequisites.Platform...)
			}
		case "incident":
			if f, err := incEng.Get(ref); err == nil {
				out = append(out, f.Prerequisites.Platform...)
			}
		}
	}
	slices.Sort(out)
	return slices.Compact(out)
}

func challengeRequiredApps(c *challenge.Challenge) []string {
	var out []string
	for _, ref := range c.Setup.All() {
		switch c.Setup.Type {
		case "scenario":
			if s, err := scenes.Get(ref); err == nil {
				out = append(out, scenes.ResolvedPrereqApps(s)...)
			}
		case "incident":
			if f, err := incEng.Get(ref); err == nil {
				if ns := incEng.ResolvedTarget(f).Namespace; appExists(ns) {
					out = append(out, ns)
				}
			}
		}
	}
	slices.Sort(out)
	return slices.Compact(out)
}

// setupSummary says what a challenge sets up. A silent challenge gives only
// the count: naming its faults would hand over the answer.
func setupSummary(c *challenge.Challenge) string {
	refs := c.Setup.All()
	if c.Silent {
		return fmt.Sprintf("%d %s, not named: finding them is the exercise", len(refs), plural(len(refs), c.Setup.Type))
	}
	return c.Setup.Type + " " + strings.Join(refs, ", ")
}

func plural(n int, word string) string {
	if n == 1 {
		return word
	}
	return word + "s"
}

func challengeStatusCmd() *cobra.Command {
	return &cobra.Command{
		Use:   "status",
		Short: "Show the active challenge and the time used",
		RunE: func(cmd *cobra.Command, _ []string) error {
			eng := challengeEngine()
			active, err := eng.Active()
			if err != nil {
				return err
			}
			out := cmd.OutOrStdout()
			if active == nil {
				fmt.Fprintln(out, "No challenge is currently active.")
				return nil
			}
			c, _ := eng.Load(active.ChallengeName)
			elapsed := active.Elapsed()
			fmt.Fprintf(out, "Challenge: %s\n", active.ChallengeName)
			if c != nil {
				fmt.Fprintf(out, "Name:      %s\n", c.DisplayName)
			}
			fmt.Fprintf(out, "Elapsed:   %s\n", formatDuration(elapsed))
			if c != nil && c.ParDuration() > 0 {
				par := c.ParDuration()
				if elapsed > par {
					fmt.Fprintf(out, "Par:       %s (over by %s)\n", c.ParTime, formatDuration(elapsed-par))
				} else {
					fmt.Fprintf(out, "Par:       %s (under by %s)\n", c.ParTime, formatDuration(par-elapsed))
				}
			}
			fmt.Fprintf(out, "Hints used: %d\n", active.HintsUsed)
			return nil
		},
	}
}

func challengeHintCmd() *cobra.Command {
	return &cobra.Command{
		Use:   "hint",
		Short: "Get the next hint (costs points)",
		RunE: func(cmd *cobra.Command, _ []string) error {
			eng := challengeEngine()
			active, err := eng.Active()
			if err != nil {
				return err
			}
			if active == nil {
				return errNoActiveChallenge
			}
			c, err := eng.Load(active.ChallengeName)
			if err != nil {
				return err
			}
			// An incident challenge uses its faults' own hints.
			hint, err := challengeGrader().NextHint()
			if err != nil {
				return err
			}
			fmt.Fprintf(cmd.OutOrStdout(), "[Hint %d/%d - -%d%% score penalty]\n\n%s\n",
				hint.Index, hint.Total, hintPenaltyValue(c), hint.Text)
			return nil
		},
	}
}

func challengeSubmitCmd() *cobra.Command {
	return &cobra.Command{
		Use:   "submit",
		Short: "Check your fix and record your score",
		Long: `Runs the challenge's checks and prints your score. When every check passes
the run ends and is recorded. When one fails, the run stays open and the command
exits 1, so a script can tell: fix what is listed and submit again.`,
		RunE: func(cmd *cobra.Command, _ []string) error {
			cmd.SilenceErrors = false // set below for a report that is its own error line
			sub, err := challengeGrader().Submit(cmd.Context(), "")
			if errors.Is(err, challenge.ErrNoActive) {
				return errNoActiveChallenge
			}
			if err != nil {
				return err
			}
			out := cmd.OutOrStdout()
			printGradingResults(out, sub.Challenge, sub.Record, sub.Checks)

			// A failed submit does not end the run: the learner can fix the
			// failing checks and submit again, or abort.
			if !sub.Passed {
				fmt.Fprintln(out, "\nStill running. Fix what is listed above and submit again,")
				fmt.Fprintln(out, "or give up and clean the lab with:  labctl challenge abort")
				// The output above is the whole report: exit 1 without an
				// error line after it.
				cmd.SilenceErrors = true
				return errSilent
			}
			if sub.CleanupErr != nil {
				fmt.Fprintf(out, "Warning: cleanup failed: %v\n", sub.CleanupErr)
			}
			recordUsage(cmd, usage.ChallengePassed, catalogItem(sub.Challenge.Name, sub.Challenge.Dir()))
			return nil
		},
	}
}

func challengeAbortCmd() *cobra.Command {
	return &cobra.Command{
		Use:   "abort",
		Short: "Give up the active challenge and undo its setup",
		RunE: func(cmd *cobra.Command, _ []string) error {
			eng := challengeEngine()
			active, err := eng.Active()
			if err != nil {
				return err
			}
			if active == nil {
				fmt.Fprintln(cmd.OutOrStdout(), "No active challenge.")
				return nil
			}
			c, err := eng.Load(active.ChallengeName)
			if err != nil {
				return err
			}

			if err := challengeGrader().Cleanup(c); err != nil {
				fmt.Fprintf(cmd.OutOrStdout(), "Warning: cleanup failed: %v\n", err)
			}

			if _, err := eng.Complete(0, 0, "aborted", ""); err != nil {
				return err
			}
			fmt.Fprintf(cmd.OutOrStdout(), "Challenge aborted: %s\n", active.ChallengeName)
			return nil
		},
	}
}

func challengeHistoryCmd() *cobra.Command {
	return &cobra.Command{
		Use:   "history",
		Short: "Show your past challenge scores",
		// Results of every kind are in 'labctl results'; this view stays,
		// hidden, for scripts that call it.
		Hidden: true,
		RunE: func(cmd *cobra.Command, _ []string) error {
			printResultsPointer(cmd, "challenge")
			eng := challengeEngine()
			history, err := eng.History()
			if err != nil {
				return err
			}
			out := cmd.OutOrStdout()
			if len(history) == 0 {
				fmt.Fprintln(out, "No challenge history yet.")
				return nil
			}
			fmt.Fprintf(out, "%-35s %-10s %-8s %-8s %-6s  %s\n",
				"CHALLENGE", "DATE", "ELAPSED", "SCORE", "HINTS", "OUTCOME")
			fmt.Fprintf(out, "%s\n", strings.Repeat("-", 80))
			for _, r := range history {
				fmt.Fprintf(out, "%-35s %-10s %-8s %-8d %-6d  %s\n",
					r.ChallengeName,
					r.StartedAt.Format("2006-01-02"),
					formatDuration(r.Elapsed),
					r.Score,
					r.HintsUsed,
					r.Outcome)
			}
			return nil
		},
	}
}

func printGradingResults(out io.Writer, c *challenge.Challenge, rec *challenge.RunRecord, results []checks.Result) {
	fmt.Fprintf(out, "\n=== Challenge Result: %s ===\n\n", c.DisplayName)
	for _, r := range results {
		mark := "✗"
		if r.Pass {
			mark = "✓"
		}
		fmt.Fprintf(out, "  %s %s\n", mark, r.Name)
		if !r.Pass && r.Error != "" {
			fmt.Fprintf(out, "      %s\n", r.Error)
		}
	}
	fmt.Fprintf(out, "\nChecks: %d/%d passed\n", rec.ChecksPassed, rec.ChecksTotal)
	fmt.Fprintf(out, "Time:   %s (par: %s)\n", formatDuration(rec.Elapsed), c.ParTime)
	fmt.Fprintf(out, "Hints:  %d used\n", rec.HintsUsed)
	fmt.Fprintf(out, "Score:  %d/100\n", rec.Score)
	// A submit that does not pass leaves the run open, so it is not over yet.
	outcome := rec.Outcome
	if outcome == "failed" {
		outcome = "not yet"
	}
	fmt.Fprintf(out, "Outcome: %s\n", outcome)
	if rec.Outcome == "passed" {
		printSignupNudge(out)
	}
}

func hintPenaltyValue(c *challenge.Challenge) int { return c.HintCost() }

func formatDuration(d time.Duration) string {
	d = d.Round(time.Second)
	if d < time.Minute {
		return fmt.Sprintf("%ds", int(d.Seconds()))
	}
	m := int(d.Minutes())
	s := int(d.Seconds()) % 60
	if s == 0 {
		return fmt.Sprintf("%dm", m)
	}
	return fmt.Sprintf("%dm%ds", m, s)
}
