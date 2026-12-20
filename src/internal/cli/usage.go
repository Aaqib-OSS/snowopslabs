// SPDX-License-Identifier: Apache-2.0

package cli

import (
	"fmt"
	"io"
	"os"
	"path/filepath"
	"strings"

	"github.com/spf13/cobra"

	"github.com/snowops-oss/snowopslabs/internal/config"
	"github.com/snowops-oss/snowopslabs/internal/usage"
)

// usageTerminal reports whether the consent question may be asked. Tests
// replace it.
var usageTerminal = func() bool { return usage.New("", "", "").Terminal() }

// usageClient is the usage counts of this process. It needs only the home
// directory, so it works without a lab.
func usageClient(cmd *cobra.Command) (*usage.Client, error) {
	home, err := config.Home()
	if err != nil {
		return nil, err
	}
	profile := os.Getenv("PROFILE")
	if cfg != nil {
		profile = cfg.Profile
	} else if lab, err := config.FindLab(projectDir); err == nil {
		if c, err := config.Load(lab); err == nil {
			profile = c.Profile
		}
	}
	if profile == "" {
		profile = "k3d"
	}
	version := cmd.Root().Version
	if version == "" {
		version = "dev"
	}
	c := usage.New(home, version, profile)
	c.Terminal = usageTerminal
	return c, nil
}

// catalogItem is the item field for a catalog name found in dir: the name when
// dir is inside the lab's own content, "external" for any other content root.
func catalogItem(name, dir string) string {
	builtin := false
	if cfg != nil && dir != "" {
		rel, err := filepath.Rel(cfg.ProjectRoot, dir)
		builtin = err == nil && rel != ".." && !strings.HasPrefix(rel, ".."+string(filepath.Separator))
	}
	return usage.Item(name, builtin)
}

// recordUsage records one success and sends the outbox. It is the last thing a
// command does, prints nothing and never fails the command. With counts off it
// does nothing and opens no connection.
func recordUsage(cmd *cobra.Command, ev usage.Event, item string) {
	c, err := usageClient(cmd)
	if err != nil {
		return
	}
	c.Record(ev, item)
	c.Flush()
}

// afterInit asks the consent question once, after init or start has printed
// its success, then records init_succeeded.
func afterInit(cmd *cobra.Command) {
	c, err := usageClient(cmd)
	if err != nil {
		return
	}
	c.Ask(os.Stdin, cmd.OutOrStdout())
	c.Record(usage.InitSucceeded, "")
	c.Flush()
}

func usageCmd() *cobra.Command {
	cmd := &cobra.Command{
		Use:   "usage",
		Short: "Anonymous usage counts: on, off, status, show",
		Long: `Usage counts are off unless you turn them on. When on, labctl sends a few
counts after a success: a lab that came up, an incident you resolved, a module
or challenge you passed. Each carries the labctl version, OS, architecture and
runtime profile, and nothing that names you, your cluster or your files.

'labctl usage show' prints exactly what would be sent. The reference page lists
every field: docs/reference/usage-counts.md.`,
	}
	cmd.AddCommand(usageOnCmd(), usageOffCmd(), usageStatusCmd(), usageShowCmd())
	return cmd
}

func usageOnCmd() *cobra.Command {
	return &cobra.Command{
		Use:   "on",
		Short: "Start sending anonymous usage counts",
		Args:  cobra.NoArgs,
		RunE: func(cmd *cobra.Command, _ []string) error {
			c, err := usageClient(cmd)
			if err != nil {
				return err
			}
			if err := c.Set(true); err != nil {
				return err
			}
			out := cmd.OutOrStdout()
			fmt.Fprintln(out, "Usage counts are on. See what is sent with `labctl usage show`; stop with `labctl usage off`.")
			if o := c.Override(); o != "" {
				fmt.Fprintf(out, "%s is set, so nothing is sent from this shell.\n", o)
			}
			return nil
		},
	}
}

func usageOffCmd() *cobra.Command {
	return &cobra.Command{
		Use:   "off",
		Short: "Stop sending usage counts and delete any not yet sent",
		Args:  cobra.NoArgs,
		RunE: func(cmd *cobra.Command, _ []string) error {
			c, err := usageClient(cmd)
			if err != nil {
				return err
			}
			if err := c.Set(false); err != nil {
				return err
			}
			fmt.Fprintln(cmd.OutOrStdout(), "Usage counts are off. Anything not yet sent is deleted.")
			return nil
		},
	}
}

func usageStatusCmd() *cobra.Command {
	return &cobra.Command{
		Use:   "status",
		Short: "Show whether usage counts are on, and where the setting lives",
		Args:  cobra.NoArgs,
		RunE: func(cmd *cobra.Command, _ []string) error {
			c, err := usageClient(cmd)
			if err != nil {
				return err
			}
			printUsageStatus(cmd.OutOrStdout(), c)
			return nil
		},
	}
}

// printUsageStatus says whether counts are on, why, where the setting lives
// and where events would go.
func printUsageStatus(out io.Writer, c *usage.Client) {
	state := "off"
	if c.Enabled() {
		state = "on"
	}
	fmt.Fprintf(out, "Usage counts: %s\n", state)
	if o := c.Override(); o != "" {
		fmt.Fprintf(out, "Forced off for this shell by %s.\n", o)
	}
	fmt.Fprintf(out, "Setting:      %s\n", c.SettingPath())
	switch url := c.URL(); {
	case url == "":
		fmt.Fprintf(out, "Sent to:      nowhere (%s is empty)\n", usage.EnvURL)
	case c.Enabled():
		fmt.Fprintf(out, "Sent to:      %s\n", url)
	default:
		fmt.Fprintf(out, "Would go to:  %s\n", url)
	}
}

// usageSamples are the items `labctl usage show` fills in. They are names from
// the built-in catalog.
var usageSamples = map[usage.Event]string{
	usage.FaultResolved:   "oom-kill",
	usage.ModulePassed:    "init-cluster",
	usage.ChallengePassed: "find-the-memory-leak",
}

func usageShowCmd() *cobra.Command {
	return &cobra.Command{
		Use:   "show",
		Short: "Print the exact JSON that would be sent for each event; sends nothing",
		Args:  cobra.NoArgs,
		RunE: func(cmd *cobra.Command, _ []string) error {
			c, err := usageClient(cmd)
			if err != nil {
				return err
			}
			printUsageShow(cmd.OutOrStdout(), c)
			return nil
		},
	}
}

// printUsageShow prints one line of JSON per event, byte for byte what is
// posted. Nothing is recorded or sent.
func printUsageShow(out io.Writer, c *usage.Client) {
	state := "Counts are off, so nothing is sent."
	if c.Enabled() {
		state = "Counts are on."
	}
	fmt.Fprintf(out, "%s This is what labctl sends for each event, with an example item:\n\n", state)
	for _, ev := range usage.Events {
		fmt.Fprintf(out, "%s\n", usage.Line(c.Preview(ev, usageSamples[ev])))
	}
	fmt.Fprintln(out, "\nThere is no install, user or session ID. The reference page lists every field.")
}

// usageDoctorLine is the one doctor line on whether counts are on.
func usageDoctorLine() string {
	home, err := config.Home()
	if err != nil {
		return ""
	}
	c := usage.New(home, "", "")
	state := "off (`labctl usage on` turns them on)"
	switch {
	case c.Enabled():
		state = "on (`labctl usage off` stops it)"
	case c.Override() != "":
		state = "off (forced by " + c.Override() + ")"
	}
	return "Usage:    counts are " + state
}

func init() {
	rootCmd.AddCommand(usageCmd())
}
