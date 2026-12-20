// SPDX-License-Identifier: Apache-2.0

package cli

import (
	"strings"
	"testing"
)

// Help hides --project-dir everywhere and lists --app only where it changes
// what runs. Both flags still work.
func TestHelp_GlobalFlags(t *testing.T) {
	groupCommands(rootCmd)
	tests := []struct {
		name    string
		args    []string
		wantApp bool
	}{
		{"root", []string{"--help"}, false},
		{"scenario", []string{"scenario", "--help"}, true},
		{"scenario subcommand", []string{"scenario", "up", "--help"}, true},
		{"incident subcommand", []string{"incident", "inject", "--help"}, true},
		{"app subcommand", []string{"app", "deploy", "--help"}, true},
		{"traffic subcommand", []string{"traffic", "start", "--help"}, true},
		{"compare subcommand", []string{"compare", "run", "--help"}, true},
		{"status", []string{"status", "--help"}, false},
		{"doctor", []string{"doctor", "--help"}, false},
		{"challenge", []string{"challenge", "start", "--help"}, false},
		{"reset", []string{"reset", "--help"}, false},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			r := newTerminal(t).runNoProject(tt.args...)
			if r.err != nil {
				t.Fatalf("labctl %v: %v\n%s", tt.args, r.err, r.stderr)
			}
			if strings.Contains(r.stdout, "--project-dir") {
				t.Errorf("help lists --project-dir:\n%s", r.stdout)
			}
			if got := strings.Contains(r.stdout, "--app "); got != tt.wantApp {
				t.Errorf("help lists --app = %v, want %v:\n%s", got, tt.wantApp, r.stdout)
			}
			if !strings.Contains(r.stdout, "--verbose") {
				t.Errorf("help should still list --verbose:\n%s", r.stdout)
			}
		})
	}
}

// A flag that help leaves out is still accepted.
func TestHelp_HiddenFlagsStillWork(t *testing.T) {
	l := newTerminal(t)
	if r := l.run("status", "--app", "echo-server"); r.err != nil && strings.Contains(r.err.Error(), "unknown flag") {
		t.Errorf("--app is rejected on status: %v", r.err)
	}
	if r := l.runNoProject("status", "--project-dir", t.TempDir()); r.err != nil && strings.Contains(r.err.Error(), "unknown flag") {
		t.Errorf("--project-dir is rejected: %v", r.err)
	}
}
