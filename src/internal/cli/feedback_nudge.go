// SPDX-License-Identifier: Apache-2.0

package cli

import (
	"fmt"
	"io"
	"os"
	"path/filepath"

	"github.com/snowops-oss/snowopslabs/internal/config"
)

// feedbackNudgeMarker flags that printFeedbackNudge has already shown its
// line on this machine. Its presence, not its content, is what matters.
const feedbackNudgeMarker = "feedback-nudge-shown"

// feedbackURL is the discussion where feedback is collected. Nothing is sent
// from the CLI; the user opens the link themselves.
const feedbackURL = "https://github.com/snowops-oss/snowopslabs/discussions/78"

// printFeedbackNudge prints one line linking to the feedback discussion the
// first time a fault is fixed by hand, then never again on this machine.
// A non-terminal run prints nothing and keeps the marker unset, so a piped
// call does not use up the one showing. Marker failures are never fatal.
func printFeedbackNudge(out io.Writer, isTerminal bool) {
	if !isTerminal {
		return
	}
	home, err := config.Home()
	if err != nil {
		return
	}
	marker := filepath.Join(home, feedbackNudgeMarker)
	if _, err := os.Stat(marker); err == nil {
		return
	}

	fmt.Fprintf(out, "\nFirst fix done. Two questions take a minute: what were you trying to do, and where did you get stuck? %s\n", feedbackURL)

	if err := os.MkdirAll(home, 0o755); err != nil {
		return
	}
	_ = os.WriteFile(marker, []byte{}, 0o644)
}

// stdoutIsTerminal reports whether os.Stdout is a character device, which
// is false when output is piped or redirected to a file.
func stdoutIsTerminal() bool {
	info, err := os.Stdout.Stat()
	return err == nil && info.Mode()&os.ModeCharDevice != 0
}
