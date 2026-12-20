// SPDX-License-Identifier: Apache-2.0

package cli

import (
	"bufio"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"runtime"
	"strings"

	"github.com/mattn/go-isatty"
	"github.com/spf13/cobra"

	"github.com/snowops-oss/snowopslabs/internal/config"
	"github.com/snowops-oss/snowopslabs/internal/labget"
	"github.com/snowops-oss/snowopslabs/internal/toolchain"
)

// labDirName is the folder in the home directory the lab is downloaded to.
const labDirName = "snowopslabs"

var (
	getDir string
	// startYes makes `labctl start` download a missing lab without asking.
	startYes bool
	// labRepoURL is the repository `labctl get` clones; tests point it at a
	// local one.
	labRepoURL = labget.RepoURL
	// stdinIsTerminal reports whether labctl can ask the user a question.
	// A character-device check is not enough: /dev/null is one too.
	stdinIsTerminal = func() bool { return isatty.IsTerminal(os.Stdin.Fd()) }
)

var getCmd = &cobra.Command{
	Use:   "get",
	Short: "Download the lab to ~/snowopslabs",
	Long: `Downloads the lab (a git clone of the stable branch, the latest release) to
~/snowopslabs, or the folder --dir names, and records it so labctl finds it
from any directory. A folder that already holds a lab is recorded as it is.

Upgrade the lab later the way you would any clone: git merge origin/stable,
then ./install.sh in it to get the matching labctl.`,
	Example: `  labctl get
  labctl get --dir ~/src/snowopslabs`,
	Args: cobra.NoArgs,
	RunE: func(cmd *cobra.Command, _ []string) error {
		dir := getDir
		if dir == "" {
			var err error
			if dir, err = defaultLabDir(); err != nil {
				return err
			}
		}
		return getLab(cmd, dir)
	},
}

// defaultLabDir is ~/snowopslabs.
func defaultLabDir() (string, error) {
	home, err := os.UserHomeDir()
	if err != nil {
		return "", fmt.Errorf("locating your home directory: %w; choose the folder with --dir", err)
	}
	return filepath.Join(home, labDirName), nil
}

// getLab downloads the lab into dir and records it.
func getLab(cmd *cobra.Command, dir string) error {
	_, err := labget.Get(cmd.Context(), toolchain.NewExec(), labget.Options{
		Dir: dir, RepoURL: labRepoURL, GOOS: runtime.GOOS,
		Out: cmd.OutOrStdout(), Err: cmd.ErrOrStderr(),
	})
	return err
}

// offerLab is what `labctl start` does when there is no lab: with --yes it
// downloads one, on a terminal it asks first, and otherwise it returns
// config.ErrNoLab.
func offerLab(cmd *cobra.Command) error {
	dir, err := defaultLabDir()
	if err != nil {
		return err
	}
	if !startYes {
		if !stdinIsTerminal() {
			return config.ErrNoLab
		}
		fmt.Fprintf(cmd.OutOrStdout(), "No lab found on this machine. Download it to %s now? [Y/n] ", homeRelative(dir))
		if !answeredYes(cmd.InOrStdin()) {
			return config.ErrNoLab
		}
	}
	return getLab(cmd, dir)
}

// answeredYes reads one answer to a [Y/n] question. Enter alone is yes; end
// of input, with no answer at all, is no.
func answeredYes(in io.Reader) bool {
	line, err := bufio.NewReader(in).ReadString('\n')
	if err != nil && line == "" {
		return false
	}
	switch strings.ToLower(strings.TrimSpace(line)) {
	case "", "y", "yes":
		return true
	}
	return false
}

// homeRelative shows a path under the home directory as ~/<rest>.
func homeRelative(path string) string {
	home, err := os.UserHomeDir()
	if err != nil {
		return path
	}
	if rel, err := filepath.Rel(home, path); err == nil && rel != "." && !strings.HasPrefix(rel, "..") {
		return "~/" + filepath.ToSlash(rel)
	}
	return path
}

func init() {
	getCmd.Flags().StringVar(&getDir, "dir", "", "folder to put the lab in (default ~/snowopslabs)")
	startCmd.Flags().BoolVarP(&startYes, "yes", "y", false, "download the lab to ~/snowopslabs without asking when there is none")
	rootCmd.AddCommand(getCmd)
}
