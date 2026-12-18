// SPDX-License-Identifier: Apache-2.0

package cli

import (
	"context"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"

	"github.com/snowops-oss/snowopslabs/internal/labtest"
)

const demoLink = "snowops://start/" + labtest.Fault

// onHost makes `open-link --new-window` see goos, and records the .command
// files it opens instead of opening them.
func onHost(t *testing.T, goos string) *[]string {
	t.Helper()
	savedOS, savedOpen := hostGOOS, openCommandFile
	t.Cleanup(func() { hostGOOS, openCommandFile = savedOS, savedOpen })
	var opened []string
	hostGOOS = goos
	openCommandFile = func(_ context.Context, path string) error {
		opened = append(opened, path)
		return nil
	}
	return &opened
}

// A confirmed link shows the command first, then runs `labctl start` for its
// fault, and keeps the window open at the end.
func TestOpenLink_ConfirmedLinkStartsTheFault(t *testing.T) {
	l := newTerminal(t)
	l.stdin = "\n"

	r := l.mustRun("open-link", demoLink)
	at := 0
	for _, want := range []string{
		"A link asks to start an incident in your lab:\n  Demo fault (" + labtest.Fault + ")\n",
		"It runs: labctl start " + labtest.Fault + "\n",
		"Press Enter to start, or close this window to cancel.\n",
		"Step 1 of 4:", "Your first incident: Demo fault",
		"Press Enter to close this window.\n",
	} {
		i := strings.Index(r.stdout[at:], want)
		if i < 0 {
			t.Fatalf("open-link does not print %q after the previous step:\n%s", want, r.stdout)
		}
		at += i
	}
	if !l.exists(faultMarker) {
		t.Error("the confirmed link did not inject its fault")
	}
}

// A browser may add a trailing slash; the link still names the same fault.
func TestOpenLink_TrailingSlash(t *testing.T) {
	l := newTerminal(t)
	l.stdin = "\n"
	l.mustRun("open-link", demoLink+"/")
	if !l.exists(faultMarker) {
		t.Error("a link with a trailing slash did not inject its fault")
	}
}

// Without Enter nothing runs: not the cluster check, not the fault.
func TestOpenLink_NotConfirmedTouchesNothing(t *testing.T) {
	l := newTerminal(t)

	r := l.run("open-link", demoLink)
	if r.exitCode() != 1 || !strings.Contains(r.stderr, "cancelled: nothing was started") {
		t.Fatalf("exit %d, stderr %q; want the link cancelled", r.exitCode(), r.stderr)
	}
	if strings.Contains(r.stdout, "Step 1") || l.exists(faultMarker) {
		t.Errorf("open-link ran before Enter was pressed:\n%s", r.stdout)
	}
	if calls := strings.Join(l.Calls(t), "\n"); strings.Contains(calls, "readyz") {
		t.Errorf("open-link asked the cluster before Enter was pressed:\n%s", calls)
	}
}

// On macOS the applet's call writes a .command file for the checked link and
// opens it; nothing runs in the applet itself.
func TestOpenLink_NewWindowWritesTheCommandFile(t *testing.T) {
	l := newTerminal(t)
	opened := onHost(t, "darwin")

	l.mustRun("open-link", "--new-window", demoLink)
	want := filepath.Join(l.Home, "link", "start.command")
	if len(*opened) != 1 || (*opened)[0] != want {
		t.Fatalf("opened %v, want [%s]", *opened, want)
	}
	body, err := os.ReadFile(want)
	if err != nil {
		t.Fatal(err)
	}
	if !strings.HasSuffix(string(body), " open-link '"+demoLink+"'\n") || !strings.HasPrefix(string(body), "#!/bin/sh\nexec '") {
		t.Errorf("start.command = %q, want it to exec labctl open-link for the link", body)
	}
	if info, err := os.Stat(want); err != nil || info.Mode().Perm() != 0o700 {
		t.Errorf("start.command mode = %v (%v), want 0700", info.Mode().Perm(), err)
	}
	if l.exists(faultMarker) {
		t.Error("--new-window injected the fault itself")
	}
}

// The .command file passes labctl's path and the link as single words, even
// when the path holds a space or a quote.
func TestWriteLinkCommand_QuotesThePath(t *testing.T) {
	dir := filepath.Join(t.TempDir(), "it's my lab")
	if err := os.MkdirAll(dir, 0o755); err != nil {
		t.Fatal(err)
	}
	exe := filepath.Join(dir, "labctl")
	if err := os.WriteFile(exe, []byte("#!/bin/sh\nfor a in \"$@\"; do echo \"[$a]\"; done\n"), 0o755); err != nil {
		t.Fatal(err)
	}
	path, err := writeLinkCommand(filepath.Join(t.TempDir(), "home"), exe, "oom-kill")
	if err != nil {
		t.Fatal(err)
	}
	out, err := exec.CommandContext(t.Context(), "sh", path).Output()
	if err != nil {
		t.Fatal(err)
	}
	if got, want := string(out), "[open-link]\n[snowops://start/oom-kill]\n"; got != want {
		t.Errorf("the .command file ran labctl with %q, want %q", got, want)
	}
}

func TestWriteLinkCommand_Failures(t *testing.T) {
	file := filepath.Join(t.TempDir(), "a-file")
	if err := os.WriteFile(file, nil, 0o600); err != nil {
		t.Fatal(err)
	}
	if _, err := writeLinkCommand(file, "/bin/labctl", "oom-kill"); err == nil || !strings.Contains(err.Error(), "creating") {
		t.Errorf("err = %v, want the link directory named", err)
	}
	home := t.TempDir()
	if err := os.MkdirAll(filepath.Join(home, "link", "start.command"), 0o700); err != nil {
		t.Fatal(err)
	}
	if _, err := writeLinkCommand(home, "/bin/labctl", "oom-kill"); err == nil || !strings.Contains(err.Error(), "writing") {
		t.Errorf("err = %v, want the .command file named", err)
	}
}

// The real opener runs `open` on the file and reports what it said when it fails.
func TestOpenCommandFile(t *testing.T) {
	l := newTerminal(t)
	l.Stub(t, "open", "#!/bin/sh\necho \"opened $1\" >> '"+filepath.Join(l.Root, "OPENED")+"'\n")
	if err := openCommandFile(t.Context(), "/x/start.command"); err != nil {
		t.Fatal(err)
	}
	if got, _ := os.ReadFile(filepath.Join(l.Root, "OPENED")); string(got) != "opened /x/start.command\n" {
		t.Errorf("open was called with %q", got)
	}

	l.Stub(t, "open", "#!/bin/sh\necho 'no application knows how to open it' >&2\nexit 1\n")
	err := openCommandFile(t.Context(), "/x/start.command")
	if err == nil || !strings.Contains(err.Error(), "no application knows how to open it") {
		t.Errorf("err = %v, want open's own message", err)
	}
}

func TestOpenLink_Failures(t *testing.T) {
	notALink := "is not a lab link: a lab link looks like snowops://start/<fault>"
	tests := []struct {
		name    string
		goos    string
		args    []string
		wantErr string
	}{
		{"no link", "", []string{"open-link"}, "accepts 1 arg"},
		{"another scheme", "", []string{"open-link", "https://start/" + labtest.Fault}, notALink},
		{"another action", "", []string{"open-link", "snowops://scenario/" + labtest.Fault}, notALink},
		{"a query", "", []string{"open-link", demoLink + "?app=x"}, notALink},
		{"an empty query", "", []string{"open-link", demoLink + "?"}, notALink},
		{"a fragment", "", []string{"open-link", demoLink + "#x"}, notALink},
		{"a port", "", []string{"open-link", "snowops://start:22/" + labtest.Fault}, notALink},
		{"a user", "", []string{"open-link", "snowops://me@start/" + labtest.Fault}, notALink},
		{"an opaque link", "", []string{"open-link", "snowops:start/" + labtest.Fault}, notALink},
		{"a deeper path", "", []string{"open-link", demoLink + "/extra"}, notALink},
		{"a path that climbs", "", []string{"open-link", "snowops://start/../" + labtest.Fault}, notALink},
		{"an encoded slash", "", []string{"open-link", "snowops://start/a%2Fb"}, notALink},
		{"a flag for a name", "", []string{"open-link", "snowops://start/-rf"}, notALink},
		{"shell characters", "", []string{"open-link", "snowops://start/a;id"}, notALink},
		{"capitals", "", []string{"open-link", "snowops://start/Demo"}, notALink},
		{"no fault", "", []string{"open-link", "snowops://start/"}, notALink},
		{"a URL that does not parse", "", []string{"open-link", "snowops://start/%zz"}, notALink},
		{"a fault not in the catalog", "", []string{"open-link", "snowops://start/ghost"}, "see 'labctl incident list'"},
		{"--new-window off macOS", "linux", []string{"open-link", "--new-window", demoLink}, "only works on macOS"},
		{"--new-window with a bad link", "darwin", []string{"open-link", "--new-window", "snowops://start/a;id"}, notALink},
		{"--new-window with an unknown fault", "darwin", []string{"open-link", "--new-window", "snowops://start/ghost"}, "see 'labctl incident list'"},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			l := newTerminal(t)
			var opened *[]string
			if tt.goos != "" {
				opened = onHost(t, tt.goos)
			}
			l.stdin = "\n"
			r := l.run(tt.args...)
			if r.exitCode() != 1 {
				t.Fatalf("exit code = %d, want 1\nstdout:\n%s", r.exitCode(), r.stdout)
			}
			if !strings.Contains(r.stderr, tt.wantErr) {
				t.Errorf("stderr = %q, want it to say %q", r.stderr, tt.wantErr)
			}
			if strings.Contains(r.stdout, "Step 1") || l.exists(faultMarker) {
				t.Errorf("a refused link ran:\n%s", r.stdout)
			}
			if opened != nil && len(*opened) != 0 {
				t.Errorf("a refused link opened %v", *opened)
			}
		})
	}
}
