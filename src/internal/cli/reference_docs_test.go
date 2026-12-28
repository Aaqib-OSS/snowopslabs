// SPDX-License-Identifier: Apache-2.0

package cli

import (
	"io/fs"
	"os"
	"path/filepath"
	"regexp"
	"slices"
	"strings"
	"testing"

	"github.com/spf13/cobra"
	"github.com/spf13/pflag"
)

func TestCLIReferenceDocumentsCommandsAndFlags(t *testing.T) {
	cliDir := filepath.Join("..", "..", "..", "docs", "reference", "cli")
	docs, err := readCLIReference(cliDir)
	if err != nil {
		t.Fatal(err)
	}

	// Include Cobra's built-ins even when no other test has run the CLI yet.
	rootCmd.InitDefaultHelpCmd()
	rootCmd.InitDefaultCompletionCmd()
	if missing := missingCLIReference(rootCmd, docs, t.Logf); len(missing) > 0 {
		t.Fatalf("CLI reference is missing commands or flags:\n  %s", strings.Join(missing, "\n  "))
	}
}

func TestMissingCLIReferenceReportsCommandAndFlag(t *testing.T) {
	root := &cobra.Command{Use: "labctl"}
	root.PersistentFlags().Bool("global", false, "global flag")
	command := &cobra.Command{Use: "sample"}
	command.Flags().Bool("enabled", false, "enable the sample")
	root.AddCommand(command)

	tests := []struct {
		name string
		docs string
		want []string
	}{
		{name: "command and flags missing", want: []string{"command: labctl", "command: labctl sample", "flag: --enabled", "flag: --global"}},
		{name: "command documented", docs: "labctl sample", want: []string{"flag: --enabled", "flag: --global"}},
		{name: "command and flags documented", docs: "labctl sample --enabled --global", want: nil},
		{name: "prefixes do not count", docs: "labctl-extra labctl sample-extra --enabled-more --global-extra", want: []string{"command: labctl sample", "flag: --enabled", "flag: --global"}},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			if got := missingCLIReference(root, tt.docs, nil); !slices.Equal(got, tt.want) {
				t.Fatalf("missingCLIReference() = %v, want %v", got, tt.want)
			}
		})
	}
}

func missingCLIReference(root *cobra.Command, docs string, logf func(string, ...any)) []string {
	var missing []string
	seenFlags := make(map[string]struct{})

	var walk func(*cobra.Command)
	walk = func(command *cobra.Command) {
		commandPath := command.CommandPath()
		if logf != nil {
			logf("CLI command: %s", commandPath)
		}
		if !containsCLIReference(docs, commandPath) {
			missing = append(missing, "command: "+commandPath)
		}

		for _, flags := range []*pflag.FlagSet{command.LocalNonPersistentFlags(), command.PersistentFlags()} {
			flags.VisitAll(func(flag *pflag.Flag) {
				if logf != nil {
					logf("CLI flag on %s: --%s", commandPath, flag.Name)
				}
				if _, ok := seenFlags[flag.Name]; ok {
					return
				}
				seenFlags[flag.Name] = struct{}{}
				if !containsCLIReference(docs, "--"+flag.Name) {
					missing = append(missing, "flag: --"+flag.Name)
				}
			})
		}

		for _, child := range command.Commands() {
			walk(child)
		}
	}

	walk(root)
	slices.Sort(missing)
	return missing
}

func containsCLIReference(docs, item string) bool {
	// A longer name such as --profile-dir must not stand in for --profile.
	const word = `[^\pL\pN_-]`
	return regexp.MustCompile(`(^|` + word + `)` + regexp.QuoteMeta(item) + `(` + word + `|$)`).MatchString(docs)
}

func readCLIReference(root string) (string, error) {
	var docs strings.Builder
	err := filepath.WalkDir(root, func(path string, entry fs.DirEntry, err error) error {
		if err != nil {
			return err
		}
		if entry.IsDir() || filepath.Ext(path) != ".md" {
			return nil
		}
		content, err := os.ReadFile(path)
		if err != nil {
			return err
		}
		docs.Write(content)
		docs.WriteByte('\n')
		return nil
	})
	return docs.String(), err
}
