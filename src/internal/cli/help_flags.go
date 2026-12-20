// SPDX-License-Identifier: Apache-2.0

package cli

import (
	"strings"

	"github.com/spf13/cobra"
	"github.com/spf13/pflag"
)

// appFlagCommands are the top-level commands (with their subcommands) where
// --app changes what runs. Help lists the flag only there; it is accepted
// everywhere.
var appFlagCommands = map[string]bool{
	"scenario": true, "incident": true, "app": true, "traffic": true, "compare": true,
}

// showsAppFlag reports whether help for cmd lists the --app flag.
func showsAppFlag(cmd *cobra.Command) bool {
	for c := cmd; c != nil; c = c.Parent() {
		if c.Parent() != nil && c.Parent().Parent() == nil {
			return appFlagCommands[c.Name()]
		}
	}
	return false
}

// inheritedFlagUsages is the Global Flags text for cmd: the flags it inherits
// that help should show. Hidden flags, and --app outside the commands in
// appFlagCommands, are left out.
func inheritedFlagUsages(cmd *cobra.Command) string {
	return shownFlagUsages(cmd, cmd.InheritedFlags())
}

// localFlagUsages is the Flags text for cmd, with the same exceptions.
func localFlagUsages(cmd *cobra.Command) string { return shownFlagUsages(cmd, cmd.LocalFlags()) }

func shownFlagUsages(cmd *cobra.Command, from *pflag.FlagSet) string {
	shown := pflag.NewFlagSet(cmd.Name(), pflag.ContinueOnError)
	from.VisitAll(func(f *pflag.Flag) {
		if f.Name == "app" && !showsAppFlag(cmd) {
			return
		}
		shown.AddFlag(f)
	})
	return strings.TrimRight(shown.FlagUsages(), " \n")
}

// useHelpFlags makes the usage template list flags through inheritedFlagUsages.
func useHelpFlags(root *cobra.Command) {
	cobra.AddTemplateFunc("inheritedFlagUsages", inheritedFlagUsages)
	cobra.AddTemplateFunc("localFlagUsages", localFlagUsages)
	tmpl := root.UsageTemplate()
	tmpl = strings.Replace(tmpl, "{{if .HasAvailableInheritedFlags}}", `{{if inheritedFlagUsages .}}`, 1)
	tmpl = strings.Replace(tmpl, "{{if .HasAvailableLocalFlags}}", `{{if localFlagUsages .}}`, 1)
	tmpl = strings.Replace(tmpl, "{{.LocalFlags.FlagUsages | trimTrailingWhitespaces}}", `{{localFlagUsages .}}`, 1)
	tmpl = strings.Replace(tmpl, "{{.InheritedFlags.FlagUsages | trimTrailingWhitespaces}}", `{{inheritedFlagUsages .}}`, 1)
	root.SetUsageTemplate(tmpl)
}
