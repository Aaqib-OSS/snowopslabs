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

// bareLab is a local repository shaped like the lab, with a stable branch
// and the tags given, as the published repository has.
func bareLab(t *testing.T, tags ...string) string {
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
	for _, tag := range tags {
		git(t, src, "tag", tag)
	}
	bare := filepath.Join(t.TempDir(), "lab.git")
	cmd := exec.Command("git", "clone", "-q", "--bare", src, bare) //nolint:gosec // test fixture
	if out, err := cmd.CombinedOutput(); err != nil {
		t.Fatalf("git clone --bare: %v\n%s", err, out)
	}
	return bare
}

// A real clone: the release tag when it is published, else stable, and the
// lab is recorded and has its .env.
func TestGet_ClonesTheRelease(t *testing.T) {
	tests := []struct {
		name, version string
		tags          []string
		wantRef       string
		wantSaid      string
	}{
		{name: "the release tag", version: "1.14.0", tags: []string{"v1.14.0"}, wantRef: "v1.14.0"},
		{name: "a tag that is not published", version: "1.15.0", tags: []string{"v1.14.0"}, wantRef: StableBranch,
			wantSaid: "v1.15.0 is not published, so the latest release (stable) is downloaded instead."},
		{name: "a development build", version: "", tags: []string{"v1.14.0"}, wantRef: StableBranch},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			file := isolate(t)
			dir := filepath.Join(t.TempDir(), "snowopslabs")
			var out bytes.Buffer
			res, err := Get(t.Context(), toolchain.NewExec(), Options{
				Dir: dir, Version: tt.version, RepoURL: bareLab(t, tt.tags...), Out: &out,
			})
			if err != nil {
				t.Fatalf("Get: %v\n%s", err, out.String())
			}
			if res.Ref != tt.wantRef || res.Existed || res.Dir != dir {
				t.Errorf("Get = %+v, want ref %s in %s", res, tt.wantRef, dir)
			}
			if got := recorded(t, file); got != dir {
				t.Errorf("recorded %q, want %q", got, dir)
			}
			if _, err := os.Stat(filepath.Join(dir, "scenarios", "a.yaml")); err != nil {
				t.Errorf("the lab content is not there: %v", err)
			}
			if data, _ := os.ReadFile(filepath.Join(dir, ".env")); string(data) != "PROFILE=k3d\n" {
				t.Errorf(".env = %q, want a copy of config/.env.example", data)
			}
			for _, want := range []string{"Downloading the lab (" + tt.wantRef + ") to " + dir, tt.wantSaid,
				"Your lab is " + dir + "; labctl uses it from any directory."} {
				if !strings.Contains(out.String(), want) {
					t.Errorf("output lacks %q:\n%s", want, out.String())
				}
			}
		})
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
	res, err := Get(t.Context(), f, Options{Dir: dir, Version: "1.14.0", Out: &out})
	if err != nil {
		t.Fatal(err)
	}
	if !res.Existed || res.Ref != "" {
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
		{name: "stable missing as well",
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
			_, err := Get(t.Context(), tt.fake(), Options{Dir: dir, Version: "1.14.0", GOOS: tt.goos})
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

// The clone command: the release tag, then stable when the tag is not
// published, from the repository given.
func TestGet_FallsBackToStable(t *testing.T) {
	isolate(t)
	dir := filepath.Join(t.TempDir(), "lab")
	f := toolchain.NewFake().
		WhenArgsContainStderr("--branch v1.15.0", "", "fatal: Remote branch v1.15.0 not found in upstream origin", 128)
	res, err := Get(t.Context(), f, Options{Dir: dir, Version: "v1.15.0"})
	if err != nil {
		t.Fatal(err)
	}
	want := []string{
		"/usr/bin/git -c advice.detachedHead=false clone --branch v1.15.0 " + RepoURL + " " + dir,
		"/usr/bin/git -c advice.detachedHead=false clone --branch stable " + RepoURL + " " + dir,
	}
	if got := f.CallStrings(); !slices.Equal(got, want) {
		t.Errorf("calls = %q, want %q", got, want)
	}
	if res.Ref != StableBranch {
		t.Errorf("ref = %q, want stable", res.Ref)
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
			_, err := Get(tt.ctx(t), f, Options{Dir: filepath.Join(t.TempDir(), "lab"), Version: "1.14.0"})
			if !errors.Is(err, tt.want) || !strings.Contains(err.Error(), "run labctl get again") {
				t.Fatalf("err = %v, want %v with the retry", err, tt.want)
			}
			if len(f.Calls()) > 1 {
				t.Errorf("calls = %q, want no fallback after the download stopped", f.CallStrings())
			}
			if _, statErr := os.Stat(file); statErr == nil {
				t.Error("a lab was recorded although the download stopped")
			}
		})
	}
}

func TestRefs(t *testing.T) {
	for version, want := range map[string][]string{
		"1.14.0":  {"v1.14.0", "stable"},
		"v1.14.0": {"v1.14.0", "stable"},
		"":        {"stable"},
	} {
		if got := Refs(version); !slices.Equal(got, want) {
			t.Errorf("Refs(%q) = %q, want %q", version, got, want)
		}
	}
}
