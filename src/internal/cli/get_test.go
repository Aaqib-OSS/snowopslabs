// SPDX-License-Identifier: Apache-2.0

package cli

import (
	"bytes"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"
)

// noLabMachine is a machine with no lab anywhere labctl looks: a fresh home,
// no record, no SNOWOPS_LAB_DIR, and a working directory outside every clone.
// It returns the home directory and the file a lab is recorded in.
func noLabMachine(t *testing.T) (home, record string) {
	t.Helper()
	home = t.TempDir()
	t.Setenv("HOME", home)
	t.Setenv("SNOWOPS_HOME", filepath.Join(home, ".snowops"))
	t.Setenv("SNOWOPS_LAB_DIR", "")
	t.Chdir(t.TempDir())
	return home, filepath.Join(home, ".snowops", "lab-dir")
}

// publishedLab is a local repository shaped like the lab, on a stable
// branch, which labctl get clones instead of the real one.
func publishedLab(t *testing.T) {
	t.Helper()
	if _, err := exec.LookPath("git"); err != nil {
		t.Skip("git is not installed")
	}
	src := t.TempDir()
	for _, f := range []string{"scenarios/a.yaml", "runtimes/README"} {
		if err := os.MkdirAll(filepath.Join(src, filepath.Dir(f)), 0o750); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(filepath.Join(src, f), []byte("x\n"), 0o600); err != nil {
			t.Fatal(err)
		}
	}
	bare := filepath.Join(t.TempDir(), "lab.git")
	for _, args := range [][]string{
		{"-C", src, "init", "-q", "-b", "stable"},
		{"-C", src, "add", "."},
		{"-C", src, "-c", "user.email=t@example.com", "-c", "user.name=t", "commit", "-qm", "lab"},
		{"clone", "-q", "--bare", src, bare},
	} {
		if out, err := exec.Command("git", args...).CombinedOutput(); err != nil { //nolint:gosec // test fixture
			t.Fatalf("git %v: %v\n%s", args, err, out)
		}
	}
	saved := labRepoURL
	labRepoURL = bare
	t.Cleanup(func() { labRepoURL = saved })
}

// typeAt runs labctl with args, stdin as the user's typing and tty as
// whether stdin is a terminal.
func typeAt(t *testing.T, tty bool, stdin string, args ...string) (string, error) {
	t.Helper()
	savedTTY := stdinIsTerminal
	stdinIsTerminal = func() bool { return tty }
	t.Cleanup(func() { stdinIsTerminal = savedTTY })

	resetCommands(t.Context(), rootCmd)
	var out bytes.Buffer
	rootCmd.SetOut(&out)
	rootCmd.SetErr(&out)
	rootCmd.SetIn(strings.NewReader(stdin))
	rootCmd.SetArgs(args)
	t.Cleanup(func() {
		rootCmd.SetOut(nil)
		rootCmd.SetErr(nil)
		rootCmd.SetIn(nil)
		rootCmd.SetArgs(nil)
	})
	err := rootCmd.ExecuteContext(t.Context())
	return out.String(), err
}

func recordedLabDir(t *testing.T, record string) string {
	t.Helper()
	data, err := os.ReadFile(record)
	if err != nil {
		return ""
	}
	return strings.TrimSpace(string(data))
}

// `labctl get` clones the lab to ~/snowopslabs, or --dir, and records it.
func TestGet(t *testing.T) {
	for _, tt := range []struct {
		name string
		args []string
		dir  func(home string) string
	}{
		{name: "the default folder", args: []string{"get"}, dir: func(home string) string { return filepath.Join(home, "snowopslabs") }},
		{name: "--dir", args: []string{"get", "--dir", "elsewhere"}, dir: func(string) string {
			wd, _ := os.Getwd()
			return filepath.Join(wd, "elsewhere")
		}},
	} {
		t.Run(tt.name, func(t *testing.T) {
			home, record := noLabMachine(t)
			publishedLab(t)
			want := tt.dir(home)

			out, err := typeAt(t, false, "", tt.args...)
			if err != nil {
				t.Fatalf("labctl get: %v\n%s", err, out)
			}
			if got := recordedLabDir(t, record); got != want {
				t.Errorf("recorded %q, want %q", got, want)
			}
			if _, err := os.Stat(filepath.Join(want, "scenarios", "a.yaml")); err != nil {
				t.Errorf("the lab was not cloned: %v", err)
			}
			if !strings.Contains(out, "Your lab is "+want+"; labctl uses it from any directory.") {
				t.Errorf("output does not name the lab:\n%s", out)
			}
		})
	}
}

// With no lab, `labctl start` downloads one when told to or when the user
// agrees, and otherwise stops with the ways to get one.
func TestStart_NoLab(t *testing.T) {
	for _, tt := range []struct {
		name         string
		tty          bool
		stdin        string
		args         []string
		wantDownload bool
		wantPrompt   bool
	}{
		{name: "enter on a terminal downloads", tty: true, stdin: "\n", args: []string{"start"}, wantDownload: true, wantPrompt: true},
		{name: "y on a terminal downloads", tty: true, stdin: "y\n", args: []string{"start"}, wantDownload: true, wantPrompt: true},
		{name: "n on a terminal stops", tty: true, stdin: "n\n", args: []string{"start"}, wantPrompt: true},
		{name: "--yes downloads without asking", args: []string{"start", "--yes"}, wantDownload: true},
		{name: "no terminal stops without asking", args: []string{"start"}},
		{name: "other commands keep the error", tty: true, stdin: "\n", args: []string{"status"}},
	} {
		t.Run(tt.name, func(t *testing.T) {
			home, record := noLabMachine(t)
			publishedLab(t)

			out, err := typeAt(t, tt.tty, tt.stdin, tt.args...)
			if prompted := strings.Contains(out, "No lab found on this machine. Download it to ~/snowopslabs now? [Y/n] "); prompted != tt.wantPrompt {
				t.Errorf("prompted = %v, want %v:\n%s", prompted, tt.wantPrompt, out)
			}
			lab := filepath.Join(home, "snowopslabs")
			if got := recordedLabDir(t, record); (got == lab) != tt.wantDownload {
				t.Errorf("recorded lab = %q, want downloaded = %v", got, tt.wantDownload)
			}
			if tt.wantDownload {
				// The fixture has no runtime profile, so start stops at the
				// configuration of the lab it has just downloaded.
				if err == nil || !strings.Contains(err.Error(), `runtime profile "k3d" not found`) {
					t.Errorf("start did not carry on with the downloaded lab: %v\n%s", err, out)
				}
				return
			}
			if err == nil || !strings.Contains(err.Error(), "labctl get") {
				t.Errorf("err = %v, want the no-lab message naming labctl get", err)
			}
		})
	}
}

func TestHomeRelative(t *testing.T) {
	home := t.TempDir()
	t.Setenv("HOME", home)
	for path, want := range map[string]string{
		filepath.Join(home, "snowopslabs"): "~/snowopslabs",
		home:                               home,
		"/elsewhere/lab":                   "/elsewhere/lab",
	} {
		if got := homeRelative(path); got != want {
			t.Errorf("homeRelative(%q) = %q, want %q", path, got, want)
		}
	}
}

func TestAnsweredYes_EnterIsYesAndEndOfInputIsNo(t *testing.T) {
	for _, tc := range []struct {
		in   string
		want bool
	}{
		{"\n", true},
		{"y\n", true},
		{"YES\n", true},
		{"n\n", false},
		{"later\n", false},
		{"", false}, // end of input with no answer, as from </dev/null
		{"y", true}, // an answer without a newline still counts
	} {
		if got := answeredYes(strings.NewReader(tc.in)); got != tc.want {
			t.Errorf("answeredYes(%q) = %v, want %v", tc.in, got, tc.want)
		}
	}
}

// `labctl get --upgrade` needs a release labctl, and leaves a lab that is
// already on that release as it is.
func TestGet_Upgrade(t *testing.T) {
	for _, tt := range []struct {
		name    string
		version string
		wantErr string
		wantOut string
	}{
		{name: "a development build refuses", version: "dev", wantErr: "development build (dev), so it has no release"},
		{name: "a lab already on the release", version: "1.14.0", wantOut: "is already 1.14.0"},
	} {
		t.Run(tt.name, func(t *testing.T) {
			home, _ := noLabMachine(t)
			lab := filepath.Join(home, "snowopslabs")
			for _, sub := range []string{"scenarios", "runtimes"} {
				if err := os.MkdirAll(filepath.Join(lab, sub), 0o750); err != nil {
					t.Fatal(err)
				}
			}
			if err := os.WriteFile(filepath.Join(lab, "LAB_VERSION"), []byte("1.14.0\n"), 0o600); err != nil {
				t.Fatal(err)
			}
			t.Setenv("SNOWOPS_LAB_DIR", lab)
			saved := rootCmd.Version
			rootCmd.Version = tt.version
			t.Cleanup(func() { rootCmd.Version = saved })

			out, err := typeAt(t, false, "", "get", "--upgrade")
			if tt.wantErr != "" {
				if err == nil || !strings.Contains(out+err.Error(), tt.wantErr) {
					t.Fatalf("err = %v, want %q\n%s", err, tt.wantErr, out)
				}
				return
			}
			if err != nil || !strings.Contains(out, tt.wantOut) {
				t.Fatalf("labctl get --upgrade: %v, want %q in:\n%s", err, tt.wantOut, out)
			}
		})
	}
}
