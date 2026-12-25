// SPDX-License-Identifier: Apache-2.0

package cli

import (
	"path/filepath"
	"strings"

	"github.com/snowops-oss/snowopslabs/internal/catalog"
	"github.com/snowops-oss/snowopslabs/internal/challenge"
	"github.com/snowops-oss/snowopslabs/internal/config"
	"github.com/snowops-oss/snowopslabs/internal/incident"
	"github.com/snowops-oss/snowopslabs/internal/scenario"
	"github.com/spf13/cobra"
)

// contentNames reads the names a lab offers for one kind of content, each with
// an optional description.
type contentNames func(lab *config.Config) ([]cobra.Completion, error)

func scenarioNames(lab *config.Config) ([]cobra.Completion, error) {
	engine := scenario.NewEngine(lab.ProjectRoot, lab.DomainSuffix, lab.Profile, catalog.ResolveRoots(lab.ProjectRoot)[1:]...)
	engine.StateRoot = lab.StateDir
	var names []cobra.Completion
	for _, s := range engine.List() {
		names = append(names, cobra.CompletionWithDesc(s.Name, s.DisplayName))
	}
	return names, nil
}

func incidentNames(lab *config.Config) ([]cobra.Completion, error) {
	engine := incident.NewEngine(lab.ProjectRoot, lab.DomainSuffix, catalog.ResolveRoots(lab.ProjectRoot)[1:]...)
	var names []cobra.Completion
	for _, f := range engine.List() {
		names = append(names, cobra.CompletionWithDesc(f.Name, f.DisplayName))
	}
	return names, nil
}

func challengeNames(lab *config.Config) ([]cobra.Completion, error) {
	dirs := catalog.KindDirs(catalog.ResolveRoots(lab.ProjectRoot), catalog.KindChallenge)
	engine := challenge.New(dirs[0], filepath.Join(lab.StateDir, "challenges"), filepath.Join(lab.StateDir, "history"), dirs[1:]...)
	all, err := engine.Challenges()
	if err != nil {
		return nil, err
	}
	var names []cobra.Completion
	for _, c := range all {
		names = append(names, cobra.CompletionWithDesc(c.Name, c.DisplayName))
	}
	return names, nil
}

func appNames(lab *config.Config) ([]cobra.Completion, error) {
	return config.ListApps(lab.ProjectRoot)
}

// completeFirstArg completes a command's first argument from names and offers
// nothing for the arguments after it.
func completeFirstArg(names contentNames) cobra.CompletionFunc {
	complete := completeNames(names)
	return func(cmd *cobra.Command, args []string, prefix string) ([]cobra.Completion, cobra.ShellCompDirective) {
		if len(args) > 0 {
			return nil, cobra.ShellCompDirectiveNoFileComp
		}
		return complete(cmd, args, prefix)
	}
}

// completeNames completes from names. It loads the lab itself, because shell
// completion skips the shared setup in PersistentPreRunE, and reads only files,
// so it works with no cluster running.
func completeNames(names contentNames) cobra.CompletionFunc {
	return func(_ *cobra.Command, _ []string, prefix string) ([]cobra.Completion, cobra.ShellCompDirective) {
		lab, err := config.Load(projectDir)
		if err != nil {
			return nil, cobra.ShellCompDirectiveError
		}
		all, err := names(lab)
		if err != nil {
			return nil, cobra.ShellCompDirectiveError
		}
		var matching []cobra.Completion
		for _, name := range all {
			if strings.HasPrefix(name, prefix) {
				matching = append(matching, name)
			}
		}
		return matching, cobra.ShellCompDirectiveNoFileComp
	}
}
