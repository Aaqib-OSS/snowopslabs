// SPDX-License-Identifier: Apache-2.0

package cli

import (
	"bytes"
	"path/filepath"
	"slices"
	"strings"
	"testing"

	"github.com/spf13/cobra"
)

// withRepoLab points --project-dir at this checkout, with labctl's state in a
// temp directory, so completion reads the content that ships.
func withRepoLab(t *testing.T) {
	t.Helper()
	t.Setenv("SNOWOPS_HOME", t.TempDir())
	t.Setenv("PROFILE", "k3d")
	old := projectDir
	t.Cleanup(func() { projectDir = old })
	projectDir = filepath.Join("..", "..", "..")
}

// removeCompletionRequest takes the hidden command that cobra adds for a
// completion request back out of rootCmd, which the other tests share.
func removeCompletionRequest() {
	for _, c := range rootCmd.Commands() {
		if c.Name() == cobra.ShellCompRequestCmd {
			rootCmd.RemoveCommand(c)
		}
	}
}

func completedNames(completions []cobra.Completion) []string {
	var names []string
	for _, c := range completions {
		name, _, _ := strings.Cut(c, "\t")
		names = append(names, name)
	}
	return names
}

func TestCompleteNames(t *testing.T) {
	withRepoLab(t)
	tests := []struct {
		name   string
		source contentNames
		prefix string
		want   string
	}{
		{"scenarios", scenarioNames, "", "backup-restore-drill"},
		{"scenarios by prefix", scenarioNames, "backup", "backup-restore-drill"},
		{"incidents", incidentNames, "", "bad-deploy-rollout"},
		{"incidents by prefix", incidentNames, "bad-", "bad-deploy-rollout"},
		{"challenges", challengeNames, "", "find-the-memory-leak"},
		{"challenges by prefix", challengeNames, "find", "find-the-memory-leak"},
		{"apps", appNames, "", "go-api"},
		{"apps by prefix", appNames, "go", "go-api"},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			completions, directive := completeNames(tt.source)(nil, nil, tt.prefix)
			if directive != cobra.ShellCompDirectiveNoFileComp {
				t.Errorf("directive = %v, want NoFileComp", directive)
			}
			names := completedNames(completions)
			if !slices.Contains(names, tt.want) {
				t.Errorf("names = %v, want %q among them", names, tt.want)
			}
			for _, name := range names {
				if !strings.HasPrefix(name, tt.prefix) {
					t.Errorf("%q does not start with %q", name, tt.prefix)
				}
			}
		})
	}
}

func TestCompleteNames_NoMatch(t *testing.T) {
	withRepoLab(t)
	completions, directive := completeNames(scenarioNames)(nil, nil, "no-such-scenario")
	if len(completions) != 0 || directive != cobra.ShellCompDirectiveNoFileComp {
		t.Errorf("got %v, %v, want nothing and NoFileComp", completions, directive)
	}
}

func TestCompleteNames_NoLab(t *testing.T) {
	withRepoLab(t)
	projectDir = t.TempDir()
	completions, directive := completeNames(scenarioNames)(nil, nil, "")
	if len(completions) != 0 || directive != cobra.ShellCompDirectiveError {
		t.Errorf("got %v, %v, want nothing and Error", completions, directive)
	}
}

func TestCompleteFirstArg_OnlyFirst(t *testing.T) {
	withRepoLab(t)
	completions, directive := completeFirstArg(scenarioNames)(nil, []string{"backup-restore-drill"}, "")
	if len(completions) != 0 || directive != cobra.ShellCompDirectiveNoFileComp {
		t.Errorf("got %v, %v, want nothing and NoFileComp", completions, directive)
	}
}

// The commands a shell completes, through cobra's hidden command, the way the
// generated scripts ask for them.
func TestCompletion_Commands(t *testing.T) {
	const scenarioName, incidentName, challengeName, app = "backup-restore-drill", "bad-deploy-rollout", "find-the-memory-leak", "go-api"
	tests := []struct {
		line string
		want string
	}{
		{"scenario up", scenarioName},
		{"scenario down", scenarioName},
		{"scenario reset", scenarioName},
		{"scenario status", scenarioName},
		{"scenario verify", scenarioName},
		{"scenario render", scenarioName},
		{"scenario info", scenarioName},
		{"incident inject", incidentName},
		{"incident resolve", incidentName},
		{"incident solution", incidentName},
		{"incident info", incidentName},
		{"challenge start", challengeName},
		{"challenge info", challengeName},
		{"app build", app},
		{"app deploy", app},
		{"app destroy", app},
		{"app verify", app},
		{"scenario up --app", app},
		{"incident inject --app", app},
		{"compare run --app", app},
	}
	for _, tt := range tests {
		t.Run(tt.line, func(t *testing.T) {
			resetCommands(t.Context(), rootCmd)
			withRepoLab(t)
			var out bytes.Buffer
			rootCmd.SetOut(&out)
			rootCmd.SetErr(&bytes.Buffer{})
			args := append([]string{cobra.ShellCompRequestCmd}, strings.Fields(tt.line)...)
			rootCmd.SetArgs(append(args, ""))
			t.Cleanup(func() {
				rootCmd.SetOut(nil)
				rootCmd.SetErr(nil)
				rootCmd.SetArgs(nil)
				removeCompletionRequest()
			})
			if err := rootCmd.ExecuteContext(t.Context()); err != nil {
				t.Fatalf("completing %q: %v", tt.line, err)
			}
			if names := completedNames(strings.Split(out.String(), "\n")); !slices.Contains(names, tt.want) {
				t.Errorf("completing %q gave %v, want %q among them", tt.line, names, tt.want)
			}
		})
	}
}
