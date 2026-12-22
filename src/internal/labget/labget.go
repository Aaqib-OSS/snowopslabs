// SPDX-License-Identifier: Apache-2.0

// Package labget downloads the lab: a git clone of the stable branch, the
// latest release, recorded so labctl finds it from any directory.
package labget

import (
	"context"
	"errors"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"time"

	"github.com/snowops-oss/snowopslabs/internal/config"
	"github.com/snowops-oss/snowopslabs/internal/toolchain"
)

// RepoURL is the repository the lab is cloned from.
const RepoURL = "https://github.com/snowops-oss/snowopslabs.git"

// StableBranch always points at the latest published release.
const StableBranch = "stable"

// cloneTimeout bounds one clone, which downloads the whole repository.
const cloneTimeout = 15 * time.Minute

// upgradeTimeout bounds fetching and applying one release.
const upgradeTimeout = 5 * time.Minute

// Options says where the lab goes.
type Options struct {
	// Dir is the folder the lab is cloned into.
	Dir string
	// RepoURL overrides RepoURL.
	RepoURL string
	// GOOS picks the git install command printed when git is missing.
	GOOS string
	// Out gets labctl's own messages and Err gets git's progress. Nil
	// discards them.
	Out, Err io.Writer
}

// Result is the lab Get left recorded.
type Result struct {
	Dir string
	// Existed is true when Dir already held a lab and nothing was cloned.
	Existed bool
}

// Get clones the lab into o.Dir unless it already holds one, then records it.
func Get(ctx context.Context, r toolchain.Runner, o Options) (Result, error) {
	out, errOut := orDiscard(o.Out), orDiscard(o.Err)
	dir, err := filepath.Abs(o.Dir)
	if err != nil {
		return Result{}, fmt.Errorf("resolving %s: %w", o.Dir, err)
	}
	res := Result{Dir: dir}

	switch {
	case config.IsLab(dir):
		res.Existed = true
		fmt.Fprintf(out, "%s already holds a lab, so nothing is downloaded.\n", dir)
	case !isEmptyOrMissing(dir):
		return Result{}, fmt.Errorf("%s already exists and is not a lab (it has no scenarios/ and runtimes/).\n"+
			"Move it away, or put the lab in another folder: labctl get --dir <folder>", dir)
	default:
		if err := clone(ctx, r, o, dir, out, errOut); err != nil {
			return Result{}, err
		}
	}

	if err := config.RecordLab(dir); err != nil {
		return Result{}, err
	}
	copyEnvExample(dir)
	fmt.Fprintf(out, "Your lab is %s; labctl uses it from any directory.\n", dir)
	return res, nil
}

// clone runs git clone of the stable branch into dir. A branch, not a tag,
// so the lab is on a branch that git pull and git merge origin/stable move.
func clone(ctx context.Context, r toolchain.Runner, o Options, dir string, out, errOut io.Writer) error {
	git, err := r.LookPath("git")
	if err != nil {
		return GitMissing(o.GOOS)
	}
	url := o.RepoURL
	if url == "" {
		url = RepoURL
	}
	ctx, cancel := context.WithTimeout(ctx, cloneTimeout)
	defer cancel()

	fmt.Fprintf(out, "Downloading the lab (the latest release) to %s...\n", dir)
	// One writer for both streams, so the process writes it from one
	// goroutine.
	_, err = r.Run(ctx, toolchain.Command{
		Path:   git,
		Args:   []string{"clone", "--branch", StableBranch, url, dir},
		Stdout: errOut,
		Stderr: errOut,
	})
	switch {
	case err == nil:
		return nil
	case ctx.Err() != nil:
		return fmt.Errorf("downloading the lab: %w; run labctl get again to retry", ctx.Err())
	default:
		return fmt.Errorf("downloading the lab from %s failed: %w.\n"+
			"Check your connection, then run labctl get again", url, err)
	}
}

// Upgrade moves the lab in o.Dir to release version (X.Y.Z): it fetches the
// tag vX.Y.Z from the repository and fast-forwards the lab to it. Git keeps
// the user's own edits, or stops before changing anything when they are in
// the way.
func Upgrade(ctx context.Context, r toolchain.Runner, o Options, version string) error {
	out, errOut := orDiscard(o.Out), orDiscard(o.Err)
	dir, err := filepath.Abs(o.Dir)
	if err != nil {
		return fmt.Errorf("resolving %s: %w", o.Dir, err)
	}
	if !config.IsLab(dir) {
		return fmt.Errorf("%s holds no lab (it has no scenarios/ and runtimes/); download one with: labctl get", dir)
	}
	if config.LabVersion(dir) == version {
		fmt.Fprintf(out, "The lab in %s is already %s.\n", dir, version)
		return nil
	}
	git, err := r.LookPath("git")
	if err != nil {
		return GitMissing(o.GOOS)
	}
	url := o.RepoURL
	if url == "" {
		url = RepoURL
	}
	tag := "v" + version
	ctx, cancel := context.WithTimeout(ctx, upgradeTimeout)
	defer cancel()

	fmt.Fprintf(out, "Moving the lab in %s to release %s...\n", dir, version)
	_, err = r.Run(ctx, toolchain.Command{
		Path:   git,
		Args:   []string{"-C", dir, "fetch", "--no-tags", url, "tag", tag},
		Stdout: errOut,
		Stderr: errOut,
	})
	switch {
	case err == nil:
	case ctx.Err() != nil:
		return fmt.Errorf("downloading release %s: %w; run labctl get --upgrade again to retry", version, ctx.Err())
	default:
		return fmt.Errorf("downloading release %s from %s failed: %w.\n"+
			"Check your connection, then run labctl get --upgrade again", version, url, err)
	}
	if _, err := r.Run(ctx, toolchain.Command{
		Path:   git,
		Args:   []string{"-C", dir, "merge", "--ff-only", tag},
		Stdout: errOut,
		Stderr: errOut,
	}); err != nil {
		return fmt.Errorf("the lab in %s cannot move to %s on its own: %w.\n"+
			"Your own commits or edits there are in the way. Keep them with git stash (or commit them), then run:\n"+
			"  cd %s && git merge %s", dir, version, err, dir, tag)
	}
	fmt.Fprintf(out, "The lab in %s is now %s.\n", dir, version)
	return nil
}

// GitMissing is the error for a machine without git, with the command that
// installs it there.
func GitMissing(goos string) error {
	fix := "sudo apt install git (Ubuntu, Debian and WSL; other distros: their package manager, such as sudo dnf install git)"
	if goos == "darwin" {
		fix = "xcode-select --install (or, with Homebrew: brew install git)"
	}
	return fmt.Errorf("git is not installed, and labctl needs it to download the lab.\n"+
		"Install it with: %s\nthen run the same labctl command again", fix)
}

// isEmptyOrMissing reports whether git can clone into dir.
func isEmptyOrMissing(dir string) bool {
	entries, err := os.ReadDir(dir)
	if errors.Is(err, os.ErrNotExist) {
		return true
	}
	return err == nil && len(entries) == 0
}

// copyEnvExample gives a new lab its .env from config/.env.example, as
// install.sh does, and keeps one the user already has.
func copyEnvExample(dir string) {
	env := filepath.Join(dir, ".env")
	if _, err := os.Stat(env); err == nil {
		return
	}
	data, err := os.ReadFile(filepath.Join(dir, "config", ".env.example")) //nolint:gosec // dir is the lab the user chose
	if err != nil {
		return
	}
	_ = os.WriteFile(env, data, 0o644) //nolint:gosec // .env is the user's own config, read like any project file
}

func orDiscard(w io.Writer) io.Writer {
	if w == nil {
		return io.Discard
	}
	return w
}
