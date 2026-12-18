// SPDX-License-Identifier: Apache-2.0

package cli

import (
	"bytes"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

// The escape hatch (incident resolve) and a silent game day that is not yet
// solved never reach printFeedbackNudge, so only the helper's own states are
// tested here.
func TestPrintFeedbackNudge_States(t *testing.T) {
	tests := []struct {
		name       string
		calls      []bool // isTerminal for each successive call
		wantPrints []bool // whether each call printed the URL
		wantMarker bool
	}{
		{"first terminal call prints", []bool{true}, []bool{true}, true},
		{"second terminal call is silent", []bool{true, true}, []bool{true, false}, true},
		{"non-terminal call prints nothing and leaves no marker", []bool{false}, []bool{false}, false},
		{"terminal call after a piped one still prints", []bool{false, true}, []bool{false, true}, true},
	}
	for _, tc := range tests {
		t.Run(tc.name, func(t *testing.T) {
			home := t.TempDir()
			t.Setenv("SNOWOPS_HOME", home)

			for i, term := range tc.calls {
				var out bytes.Buffer
				printFeedbackNudge(&out, term)
				if got := strings.Contains(out.String(), feedbackURL); got != tc.wantPrints[i] {
					t.Fatalf("call %d: printed URL = %v, want %v (output %q)", i, got, tc.wantPrints[i], out.String())
				}
				if !tc.wantPrints[i] && out.Len() != 0 {
					t.Fatalf("call %d: expected no output, got %q", i, out.String())
				}
			}

			_, err := os.Stat(filepath.Join(home, feedbackNudgeMarker))
			if gotMarker := err == nil; gotMarker != tc.wantMarker {
				t.Fatalf("marker present = %v, want %v", gotMarker, tc.wantMarker)
			}
		})
	}
}

func TestPrintFeedbackNudge_MissingHomeDoesNotPanic(t *testing.T) {
	t.Setenv("SNOWOPS_HOME", "")
	t.Setenv("HOME", "")

	var out bytes.Buffer
	printFeedbackNudge(&out, true) // must not panic even if config.Home() errors
}

func TestStdoutIsTerminal_NotATerminalUnderTest(t *testing.T) {
	r, w, err := os.Pipe()
	if err != nil {
		t.Fatal(err)
	}
	defer r.Close()
	defer w.Close()
	old := os.Stdout
	os.Stdout = w
	defer func() { os.Stdout = old }()

	if stdoutIsTerminal() {
		t.Fatal("a pipe must not count as a terminal")
	}
}
