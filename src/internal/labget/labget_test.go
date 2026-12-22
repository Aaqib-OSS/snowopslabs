// SPDX-License-Identifier: Apache-2.0

package labget

import (
	"bytes"
	"context"
	"errors"
	"os"
	"os/exec"
	"path/filepath"
	"slices"
	"strings"
	"testing"
	"time"

	"github.com/snowops-oss/snowopslabs/internal/toolchain"
)

// isolate points labctl's state at a fresh directory and returns the file
// the lab is recorded in.
func isolate(t *testing.T) string {
	t.Helper()
	home := t.TempDir()
	t.Setenv("SNOWOPS_HOME", home)
	return filepath.Join(home, "lab-dir")
}

func recorded(t *testing.T, file string) string {
	t.Helper()
	data, err := os.ReadFile(file)
	if err != nil {
		t.Fatalf("the lab was not recorded: %v", err)
	}
	return strings.TrimSpace(string(data))
}

func mkLab(t *testing.T, dir string) {
	t.Helper()
	for _, sub := range []string{"scenarios", "runtimes", "config"} {
		if err := os.MkdirAll(filepath.Join(dir, sub), 0o750); err != nil {
			t.Fatal(err)
		}
	}
}

// git runs the real git for a fixture repository.
func git(t *testing.T, dir string, args ...string) {
	t.Helper()
	cmd := exec.Command("git", append([]string{"-C", dir, "-c", "user.email=t@example.com", "-c", "user.name=t"}, args...)...) //nolint:gosec // test fixture
	if out, err := cmd.CombinedOutput(); err != nil {
		t.Fatalf("git %s: %v\n%s", strings.Join(args, " "), err, out)
	}
}

// bareLab is a local repository shaped like the lab, as the published one
// is: a stable branch with a release tag, and a main branch, the default,
// one commit ahead.
func bareLab(t *testing.T) string {
	t.Helper()
	if _, err := exec.LookPath("git"); err != nil {
		t.Skip("git is not installed")
	}
	src := t.TempDir()
	mkLab(t, src)
	for _, f := range []string{"scenarios/a.yaml", "runtimes/k3d.env"} {
		if err := os.WriteFile(filepath.Join(src, f), []byte("x\n"), 0o600); err != nil {
			t.Fatal(err)
		}
	}
	if err := os.WriteFile(filepath.Join(src, "config", ".env.example"), []byte("PROFILE=k3d\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	git(t, src, "init", "-q", "-b", StableBranch)
	git(t, src, "add", ".")
	git(t, src, "commit", "-qm", "lab")
	git(t, src, "tag", "-a", "-m", "release", "v1.14.0")
	git(t, src, "checkout", "-q", "-b", "main")
	if err := os.WriteFile(filepath.Join(src, "ON_MAIN"), nil, 0o600); err != nil {
		t.Fatal(err)
	}
	git(t, src, "add", ".")
	git(t, src, "commit", "-qm", "development")
	bare := filepath.Join(t.TempDir(), "lab.git")
	cmd := exec.Command("git", "clone", "-q", "--bare", src, bare) //nolint:gosec // test fixture
	if out, err := cmd.CombinedOutput(); err != nil {
		t.Fatalf("git clone --bare: %v\n%s", err, out)
	}
	return bare
}

// A real clone: the stable branch, checked out as a branch (not a detached
// tag), recorded, with its .env.
func TestGet_ClonesStable(t *testing.T) {
	file := isolate(t)
	dir := filepath.Join(t.TempDir(), "snowopslabs")
	var out, progress bytes.Buffer
	res, err := Get(t.Context(), toolchain.NewExec(), Options{Dir: dir, RepoURL: bareLab(t), Out: &out, Err: &progress})
	if err != nil {
		t.Fatalf("Get: %v\n%s%s", err, out.String(), progress.String())
	}
	if res.Existed || res.Dir != dir {
		t.Errorf("Get = %+v, want a new lab in %s", res, dir)
	}
	head, err := exec.Command("git", "-C", dir, "symbolic-ref", "--short", "HEAD").Output() //nolint:gosec // test fixture
	if err != nil || strings.TrimSpace(string(head)) != StableBranch {
		t.Errorf("the lab is on %q (%v), want the stable branch", head, err)
	}
	if _, err := os.Stat(filepath.Join(dir, "ON_MAIN")); err == nil {
		t.Error("the lab is main, not stable")
	}
	if got := recorded(t, file); got != dir {
		t.Errorf("recorded %q, want %q", got, dir)
	}
	if data, _ := os.ReadFile(filepath.Join(dir, ".env")); string(data) != "PROFILE=k3d\n" {
		t.Errorf(".env = %q, want a copy of config/.env.example", data)
	}
	for _, want := range []string{"Downloading the lab (the latest release) to " + dir,
		"Your lab is " + dir + "; labctl uses it from any directory."} {
		if !strings.Contains(out.String(), want) {
			t.Errorf("output lacks %q:\n%s", want, out.String())
		}
	}
	if strings.Contains(progress.String(), "not a commit") || strings.Contains(progress.String(), "detached") {
		t.Errorf("git warned about the checkout:\n%s", progress.String())
	}
}

// A folder that already holds a lab is recorded as it is, and its .env kept.
func TestGet_ExistingLab(t *testing.T) {
	file := isolate(t)
	dir := t.TempDir()
	mkLab(t, dir)
	if err := os.WriteFile(filepath.Join(dir, ".env"), []byte("CLUSTER_NAME=mine\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(dir, "config", ".env.example"), []byte("PROFILE=k3d\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	f := toolchain.NewFake()
	var out bytes.Buffer
	res, err := Get(t.Context(), f, Options{Dir: dir, Out: &out})
	if err != nil {
		t.Fatal(err)
	}
	if !res.Existed {
		t.Errorf("Get = %+v, want the existing lab", res)
	}
	if len(f.Calls()) != 0 {
		t.Errorf("ran %v for a lab that is already there", f.CallStrings())
	}
	if got := recorded(t, file); got != dir {
		t.Errorf("recorded %q, want %q", got, dir)
	}
	if data, _ := os.ReadFile(filepath.Join(dir, ".env")); string(data) != "CLUSTER_NAME=mine\n" {
		t.Errorf("the user's .env was replaced: %q", data)
	}
	if !strings.Contains(out.String(), "already holds a lab, so nothing is downloaded") {
		t.Errorf("output does not say the lab was kept:\n%s", out.String())
	}
}

func TestGet_Refused(t *testing.T) {
	notLab := t.TempDir()
	if err := os.WriteFile(filepath.Join(notLab, "notes.txt"), nil, 0o600); err != nil {
		t.Fatal(err)
	}
	tests := []struct {
		name    string
		dir     string
		fake    func() *toolchain.Fake
		goos    string
		wantErr []string
	}{
		{name: "a folder that is not a lab", dir: notLab, fake: toolchain.NewFake,
			wantErr: []string{"already exists and is not a lab", "labctl get --dir <folder>"}},
		{name: "no git on macOS", goos: "darwin",
			fake:    func() *toolchain.Fake { return &toolchain.Fake{Available: map[string]string{}} },
			wantErr: []string{"git is not installed", "xcode-select --install", "brew install git"}},
		{name: "no git on Linux and WSL", goos: "linux",
			fake:    func() *toolchain.Fake { return &toolchain.Fake{Available: map[string]string{}} },
			wantErr: []string{"git is not installed", "sudo apt install git", "WSL"}},
		{name: "a failed download",
			fake: func() *toolchain.Fake {
				return toolchain.NewFake().WhenArgsContainStderr("clone", "", "fatal: unable to access", 128)
			},
			wantErr: []string{"downloading the lab from " + RepoURL + " failed", "fatal: unable to access", "run labctl get again"}},
		{name: "no stable branch",
			fake: func() *toolchain.Fake {
				return toolchain.NewFake().WhenArgsContainStderr("clone", "", "fatal: Remote branch x not found in upstream origin", 128)
			},
			wantErr: []string{"failed", "not found in upstream"}},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			file := isolate(t)
			dir := tt.dir
			if dir == "" {
				dir = filepath.Join(t.TempDir(), "snowopslabs")
			}
			_, err := Get(t.Context(), tt.fake(), Options{Dir: dir, GOOS: tt.goos})
			if err == nil {
				t.Fatal("Get succeeded")
			}
			for _, want := range tt.wantErr {
				if !strings.Contains(err.Error(), want) {
					t.Errorf("error lacks %q:\n%v", want, err)
				}
			}
			if _, statErr := os.Stat(file); statErr == nil {
				t.Error("a lab was recorded although none was downloaded")
			}
		})
	}
}

// The clone command is the stable branch of the repository, into the folder.
func TestGet_CloneCommand(t *testing.T) {
	isolate(t)
	dir := filepath.Join(t.TempDir(), "lab")
	f := toolchain.NewFake()
	if _, err := Get(t.Context(), f, Options{Dir: dir}); err != nil {
		t.Fatal(err)
	}
	want := []string{"/usr/bin/git clone --branch stable " + RepoURL + " " + dir}
	if got := f.CallStrings(); !slices.Equal(got, want) {
		t.Errorf("calls = %q, want %q", got, want)
	}
}

func TestGet_Context(t *testing.T) {
	tests := []struct {
		name string
		ctx  func(t *testing.T) context.Context
		want error
	}{
		{name: "cancelled", want: context.Canceled, ctx: func(t *testing.T) context.Context {
			ctx, cancel := context.WithCancel(t.Context())
			cancel()
			return ctx
		}},
		{name: "deadline exceeded", want: context.DeadlineExceeded, ctx: func(t *testing.T) context.Context {
			ctx, cancel := context.WithTimeout(t.Context(), 20*time.Millisecond)
			t.Cleanup(cancel)
			return ctx
		}},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			file := isolate(t)
			f := toolchain.NewFake().WhenArgsContainBlock("clone", time.Minute)
			_, err := Get(tt.ctx(t), f, Options{Dir: filepath.Join(t.TempDir(), "lab")})
			if !errors.Is(err, tt.want) || !strings.Contains(err.Error(), "run labctl get again") {
				t.Fatalf("err = %v, want %v with the retry", err, tt.want)
			}
			if len(f.Calls()) > 1 {
				t.Errorf("calls = %q, want at most the one clone", f.CallStrings())
			}
			if _, statErr := os.Stat(file); statErr == nil {
				t.Error("a lab was recorded although the download stopped")
			}
		})
	}
}

// releasedLab is a lab cloned at release 1.14.0, and the repository it came
// from, which has since published 1.15.0 with a change to LAB_VERSION and
// scenarios/a.yaml.
func releasedLab(t *testing.T) (lab, repo string) {
	t.Helper()
	if _, err := exec.LookPath("git"); err != nil {
		t.Skip("git is not installed")
	}
	src := t.TempDir()
	mkLab(t, src)
	write := func(dir, f, data string) {
		t.Helper()
		if err := os.WriteFile(filepath.Join(dir, f), []byte(data), 0o600); err != nil {
			t.Fatal(err)
		}
	}
	write(src, "LAB_VERSION", "1.14.0\n")
	write(src, "scenarios/a.yaml", "old\n")
	write(src, "runtimes/k3d.env", "x\n")
	git(t, src, "init", "-q", "-b", StableBranch)
	git(t, src, "add", ".")
	git(t, src, "commit", "-qm", "release 1.14.0")
	git(t, src, "tag", "-a", "-m", "release", "v1.14.0")
	repo = filepath.Join(t.TempDir(), "lab.git")
	if out, err := exec.Command("git", "clone", "-q", "--bare", src, repo).CombinedOutput(); err != nil { //nolint:gosec // test fixture
		t.Fatalf("git clone --bare: %v\n%s", err, out)
	}
	lab = filepath.Join(t.TempDir(), "snowopslabs")
	if out, err := exec.Command("git", "clone", "-q", "--branch", StableBranch, repo, lab).CombinedOutput(); err != nil { //nolint:gosec // test fixture
		t.Fatalf("git clone: %v\n%s", err, out)
	}
	write(src, "LAB_VERSION", "1.15.0\n")
	write(src, "scenarios/a.yaml", "new\n")
	git(t, src, "commit", "-qam", "release 1.15.0")
	git(t, src, "tag", "-a", "-m", "release", "v1.15.0")
	git(t, src, "push", "-q", repo, "v1.15.0")
	return lab, repo
}

// Upgrade moves a clean lab to the release, and keeps an edit git can carry.
func TestUpgrade_MovesToRelease(t *testing.T) {
	lab, repo := releasedLab(t)
	if err := os.WriteFile(filepath.Join(lab, "runtimes", "k3d.env"), []byte("mine\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	var out, progress bytes.Buffer
	if err := Upgrade(t.Context(), toolchain.NewExec(), Options{Dir: lab, RepoURL: repo, Out: &out, Err: &progress}, "1.15.0"); err != nil {
		t.Fatalf("Upgrade: %v\n%s%s", err, out.String(), progress.String())
	}
	if got, _ := os.ReadFile(filepath.Join(lab, "LAB_VERSION")); string(got) != "1.15.0\n" {
		t.Errorf("LAB_VERSION = %q, want 1.15.0", got)
	}
	if got, _ := os.ReadFile(filepath.Join(lab, "runtimes", "k3d.env")); string(got) != "mine\n" {
		t.Errorf("the user's edit was lost: %q", got)
	}
	if !strings.Contains(out.String(), "The lab in "+lab+" is now 1.15.0.") {
		t.Errorf("output does not say the lab moved:\n%s", out.String())
	}
}

// An edit to a file the release changes stops the upgrade with the way on,
// and leaves the lab and the edit as they were.
func TestUpgrade_EditInTheWay(t *testing.T) {
	lab, repo := releasedLab(t)
	if err := os.WriteFile(filepath.Join(lab, "scenarios", "a.yaml"), []byte("mine\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	err := Upgrade(t.Context(), toolchain.NewExec(), Options{Dir: lab, RepoURL: repo}, "1.15.0")
	if err == nil {
		t.Fatal("Upgrade succeeded over an edit the release changes")
	}
	for _, want := range []string{"cannot move to 1.15.0 on its own", "git stash", "git merge v1.15.0"} {
		if !strings.Contains(err.Error(), want) {
			t.Errorf("error lacks %q:\n%v", want, err)
		}
	}
	if got, _ := os.ReadFile(filepath.Join(lab, "LAB_VERSION")); string(got) != "1.14.0\n" {
		t.Errorf("LAB_VERSION = %q, want the lab left on 1.14.0", got)
	}
	if got, _ := os.ReadFile(filepath.Join(lab, "scenarios", "a.yaml")); string(got) != "mine\n" {
		t.Errorf("the user's edit was lost: %q", got)
	}
}

func TestUpgrade_Refused(t *testing.T) {
	lab := t.TempDir()
	mkLab(t, lab)
	if err := os.WriteFile(filepath.Join(lab, "LAB_VERSION"), []byte("1.14.0\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	tests := []struct {
		name    string
		dir     string
		fake    *toolchain.Fake
		wantErr []string
	}{
		{name: "a folder with no lab", dir: t.TempDir(), fake: toolchain.NewFake(),
			wantErr: []string{"holds no lab", "labctl get"}},
		{name: "no git", dir: lab, fake: &toolchain.Fake{Available: map[string]string{}},
			wantErr: []string{"git is not installed"}},
		{name: "a failed download", dir: lab,
			fake:    toolchain.NewFake().WhenArgsContainStderr("fetch", "", "fatal: couldn't find remote ref v1.15.0", 128),
			wantErr: []string{"downloading release 1.15.0 from " + RepoURL + " failed", "couldn't find remote ref", "labctl get --upgrade again"}},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			err := Upgrade(t.Context(), tt.fake, Options{Dir: tt.dir}, "1.15.0")
			if err == nil {
				t.Fatal("Upgrade succeeded")
			}
			for _, want := range tt.wantErr {
				if !strings.Contains(err.Error(), want) {
					t.Errorf("error lacks %q:\n%v", want, err)
				}
			}
		})
	}
}

// A lab already on the release runs no git, and the commands are the tag's
// fetch and a fast-forward to it.
func TestUpgrade_Commands(t *testing.T) {
	lab := t.TempDir()
	mkLab(t, lab)
	if err := os.WriteFile(filepath.Join(lab, "LAB_VERSION"), []byte("1.14.0\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	f := toolchain.NewFake()
	var out bytes.Buffer
	if err := Upgrade(t.Context(), f, Options{Dir: lab, Out: &out}, "1.14.0"); err != nil {
		t.Fatal(err)
	}
	if len(f.Calls()) != 0 || !strings.Contains(out.String(), "is already 1.14.0") {
		t.Errorf("calls = %q, output %q; want none and the lab named as current", f.CallStrings(), out.String())
	}
	if err := Upgrade(t.Context(), f, Options{Dir: lab}, "1.15.0"); err != nil {
		t.Fatal(err)
	}
	want := []string{
		"/usr/bin/git -C " + lab + " fetch --no-tags " + RepoURL + " tag v1.15.0",
		"/usr/bin/git -C " + lab + " merge --ff-only v1.15.0",
	}
	if got := f.CallStrings(); !slices.Equal(got, want) {
		t.Errorf("calls = %q, want %q", got, want)
	}
}

func TestUpgrade_Context(t *testing.T) {
	lab := t.TempDir()
	mkLab(t, lab)
	ctx, cancel := context.WithCancel(t.Context())
	cancel()
	f := toolchain.NewFake().WhenArgsContainBlock("fetch", time.Minute)
	err := Upgrade(ctx, f, Options{Dir: lab}, "1.15.0")
	if !errors.Is(err, context.Canceled) || !strings.Contains(err.Error(), "run labctl get --upgrade again") {
		t.Fatalf("err = %v, want context.Canceled with the retry", err)
	}
}
