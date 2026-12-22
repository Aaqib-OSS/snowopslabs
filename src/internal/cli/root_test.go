// SPDX-License-Identifier: Apache-2.0

package cli

import (
	"bytes"
	"context"
	"go/ast"
	"go/parser"
	"go/token"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"testing"

	"github.com/snowops-oss/snowopslabs/internal/labtest"
)

// TestMainStaysTrivial guards ADR-0005's entrypoint rule.
//
// The coverage gate does not measure cmd/labctl, so main must contain no
// logic: it only calls internal/cli, where code is tested.
func TestMainStaysTrivial(t *testing.T) {
	path := filepath.Join("..", "..", "cmd", "labctl", "main.go")
	src, err := os.ReadFile(path)
	if err != nil {
		t.Fatalf("reading %s: %v", path, err)
	}

	fset := token.NewFileSet()
	file, err := parser.ParseFile(fset, path, src, parser.SkipObjectResolution)
	if err != nil {
		t.Fatalf("parsing %s: %v", path, err)
	}

	var mainFn *ast.FuncDecl
	var otherDecls []string
	for _, decl := range file.Decls {
		fn, ok := decl.(*ast.FuncDecl)
		if !ok {
			// No declarations except `var version`, which the linker sets
			// with -X main.version and so must be in package main.
			if gen, ok := decl.(*ast.GenDecl); ok && gen.Tok != token.IMPORT {
				if !isVersionVar(gen) {
					otherDecls = append(otherDecls, gen.Tok.String())
				}
			}
			continue
		}
		if fn.Name.Name == "main" {
			mainFn = fn
			continue
		}
		otherDecls = append(otherDecls, "func "+fn.Name.Name)
	}

	if mainFn == nil {
		t.Fatal("cmd/labctl/main.go has no main function")
	}

	if len(otherDecls) > 0 {
		t.Errorf("cmd/labctl/main.go declares %s - move it into internal/cli, "+
			"where the coverage gate applies (ADR-0005)", strings.Join(otherDecls, ", "))
	}

	// main must be a single call into internal/cli.
	if n := len(mainFn.Body.List); n > 1 {
		t.Errorf("main() has %d statements, want 1 - cmd/labctl is an entrypoint only (ADR-0005). "+
			"Move the logic into internal/cli so it can be tested.", n)
	}
}

// isVersionVar reports whether a declaration is exactly `var version = …`, the
// single build-stamped variable cmd/labctl is permitted to hold.
func isVersionVar(gen *ast.GenDecl) bool {
	if gen.Tok != token.VAR || len(gen.Specs) != 1 {
		return false
	}
	vs, ok := gen.Specs[0].(*ast.ValueSpec)
	if !ok || len(vs.Names) != 1 {
		return false
	}
	return vs.Names[0].Name == "version"
}

// TestPersistentPreRunSkipsEnvironmentDependentCommands checks that commands
// which must work in a broken environment, such as doctor, skip the setup in
// PersistentPreRunE.
func TestPersistentPreRunSkipsEnvironmentDependentCommands(t *testing.T) {
	path := "root.go"
	src, err := os.ReadFile(path)
	if err != nil {
		t.Fatalf("reading %s: %v", path, err)
	}

	for _, name := range []string{"doctor", "runs"} {
		if !strings.Contains(string(src), `"`+name+`"`) {
			t.Errorf("%q is not exempted from PersistentPreRunE; it must run without a loaded config", name)
		}
	}
}

func TestWithUserBin(t *testing.T) {
	tests := []struct{ path, want string }{
		{"/usr/bin:/bin", "/h/.local/bin:/usr/bin:/bin"},
		{"/h/.local/bin:/usr/bin", "/h/.local/bin:/usr/bin"},
		{"/usr/bin:/h/.local/bin", "/usr/bin:/h/.local/bin"},
		{"", "/h/.local/bin"},
	}
	for _, tt := range tests {
		if got := withUserBin(tt.path, "/h/.local/bin"); got != tt.want {
			t.Errorf("withUserBin(%q) = %q, want %q", tt.path, got, tt.want)
		}
	}
}

func TestVersionSkew(t *testing.T) {
	const (
		built = "e74f3d4aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
		other = "9c1d0e2bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
	)
	tests := []struct {
		name    string
		binary  string
		commit  string
		content string
		head    string
		want    []string // substrings of the warning; nil means no warning
	}{
		{name: "release equal", binary: "1.5.0", content: "1.5.0"},
		{name: "release equal with a v prefix", binary: "v1.5.0", content: "1.5.0"},
		{name: "labctl older than the lab", binary: "1.4.0", content: "1.5.0",
			want: []string{"labctl is 1.4.0", "is 1.5.0", "Upgrade labctl to match it", "brew upgrade snowopslabs"}},
		{name: "labctl newer than the lab", binary: "1.6.0", content: "1.5.0",
			want: []string{"labctl is 1.6.0", "is 1.5.0", "Bring the lab up to 1.6.0", "labctl get --upgrade"}},
		{name: "labctl newer by a two-digit minor", binary: "1.10.0", content: "1.9.0", want: []string{"labctl get --upgrade"}},
		{name: "release against development content", binary: "1.5.0", content: "1.6.0-dev",
			want: []string{"development content (1.6.0-dev)", "make cli-install"}},
		{name: "lab without LAB_VERSION", binary: "1.5.0"},
		{name: "dev older", binary: "1.4.0-4-ge74f3d4-dirty", commit: "e74f3d4", content: "1.5.0-dev", head: other,
			want: []string{"development build of commit e74f3d4", "commit 9c1d0e2", "may be older", "make cli-install"}},
		{name: "dev equal", binary: "1.4.0-4-ge74f3d4", commit: "e74f3d4", content: "1.5.0-dev", head: built},
		{name: "dev equal with the full commit", binary: "dev", commit: built, content: "1.5.0-dev", head: built},
		{name: "dev with no signal", binary: "dev", content: "1.5.0-dev", head: built,
			want: []string{"development build, so it cannot be checked", "make cli-install"}},
		{name: "dev in a lab with no readable commit", binary: "dev", commit: built, content: "1.5.0-dev",
			want: []string{"cannot be checked", "make cli-install"}},
		{name: "dev against a lab without LAB_VERSION", binary: "dev", commit: built, head: other},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			got := versionSkew(tt.binary, tt.commit, tt.content, tt.head, "/lab", "brew upgrade snowopslabs")
			if tt.want == nil && got != "" {
				t.Fatalf("versionSkew = %q, want no warning", got)
			}
			if tt.want != nil && got == "" {
				t.Fatalf("versionSkew said nothing, want a warning with %q", tt.want)
			}
			for _, sub := range tt.want {
				if !strings.Contains(got, sub) {
					t.Errorf("warning %q lacks %q", got, sub)
				}
			}
		})
	}
}

func TestReleaseNewer(t *testing.T) {
	tests := []struct {
		a, b string
		want bool
	}{
		{"1.15.0", "1.14.0", true},
		{"1.10.0", "1.9.0", true},
		{"2.0.0", "1.99.9", true},
		{"1.14.1", "1.14.0", true},
		{"1.14.0", "1.14.0", false},
		{"1.9.0", "1.10.0", false},
		{"1.14", "1.13.0", false},
		{"1.x.0", "1.13.0", false},
	}
	for _, tt := range tests {
		if got := releaseNewer(tt.a, tt.b); got != tt.want {
			t.Errorf("releaseNewer(%q, %q) = %v, want %v", tt.a, tt.b, got, tt.want)
		}
	}
}

// labctlUpgrade names brew for a labctl the snowopslabs cask installed,
// reached through the symlink brew puts on PATH, and install.sh in the lab for
// any other, including the unrelated labctl formula in homebrew-core.
func TestLabctlUpgrade(t *testing.T) {
	prefix := t.TempDir()
	link := func(t *testing.T, target string) string {
		t.Helper()
		if err := os.MkdirAll(filepath.Dir(target), 0o750); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(target, nil, 0o600); err != nil {
			t.Fatal(err)
		}
		bin := filepath.Join(t.TempDir(), "labctl")
		if err := os.Symlink(target, bin); err != nil {
			t.Fatal(err)
		}
		return bin
	}
	tests := []struct {
		name string
		exe  func(t *testing.T) string
		want string
	}{
		{name: "the snowopslabs cask", want: "brew upgrade snowopslabs",
			exe: func(t *testing.T) string {
				return link(t, filepath.Join(prefix, "Caskroom", "snowopslabs", "1.15.0", "labctl"))
			}},
		{name: "another project's labctl formula", want: "cd /lab && ./install.sh",
			exe: func(t *testing.T) string {
				return link(t, filepath.Join(prefix, "Cellar", "labctl", "0.1.126", "bin", "labctl"))
			}},
		{name: "install.sh in ~/.local/bin", want: "cd /lab && ./install.sh",
			exe: func(*testing.T) string { return filepath.Join(prefix, ".local", "bin", "labctl") }},
		{name: "an unknown path", want: "cd /lab && ./install.sh", exe: func(*testing.T) string { return "" }},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			if got := labctlUpgrade(tt.exe(t), "/lab"); got != tt.want {
				t.Errorf("labctlUpgrade = %q, want %q", got, tt.want)
			}
		})
	}
}

func TestBuildCommit(t *testing.T) {
	tests := []struct{ version, want string }{
		{"1.4.0-4-ge74f3d4-dirty", "e74f3d4"},
		{"v1.4.0-4-ge74f3d4", "e74f3d4"},
		{"e74f3d4", "e74f3d4"},
		{"e74f3d4-dirty", "e74f3d4"},
	}
	for _, tt := range tests {
		if got := buildCommit(tt.version); got != tt.want {
			t.Errorf("buildCommit(%q) = %q, want %q", tt.version, got, tt.want)
		}
	}
	// A test binary carries no stamped revision to read, but a release version
	// has no commit in it, so the lookup must not invent one.
	if got := buildCommit("1.4.0"); len(got) != 0 && len(got) != 40 {
		t.Errorf("buildCommit(1.4.0) = %q, want empty or a full revision", got)
	}
}

func TestIsDevBuild(t *testing.T) {
	tests := map[string]bool{
		"dev": true, "1.4.0-4-ge74f3d4-dirty": true, "0.0.0-20250101-abc": true, "1.4.0+meta": true,
		"e74f3d4": true, "1.4.0": false, "1.13.0": false,
	}
	for v, want := range tests {
		if got := isDevBuild(v); got != want {
			t.Errorf("isDevBuild(%q) = %v, want %v", v, got, want)
		}
	}
}

func TestShortCommit(t *testing.T) {
	if got := shortCommit("e74f3d4aaaa"); got != "e74f3d4" {
		t.Errorf("shortCommit = %q", got)
	}
	if got := shortCommit("abc"); got != "abc" {
		t.Errorf("shortCommit(short) = %q", got)
	}
}

// Every top-level command is in a help group, except the ones cobra supplies,
// and the groups print in the order a newcomer reaches for them.
func TestCommandGroups(t *testing.T) {
	groupCommands(rootCmd)
	groupCommands(rootCmd) // a second call adds nothing and changes nothing

	cobraOwn := map[string]bool{"help": true, "completion": true, "version": true}
	root := rootCmd
	root.InitDefaultHelpCmd()
	root.InitDefaultCompletionCmd()
	for _, c := range root.Commands() {
		switch {
		case hiddenCommands[c.Name()]:
			if !c.Hidden {
				t.Errorf("%s should be hidden from the help", c.Name())
			}
		case cobraOwn[c.Name()]:
			if c.GroupID != "" {
				t.Errorf("%s is in group %q, want cobra's Additional Commands", c.Name(), c.GroupID)
			}
		case c.GroupID == "":
			t.Errorf("%s has no group: add it to commandGroups so labctl --help lists it", c.Name())
		case !root.ContainsGroup(c.GroupID):
			t.Errorf("%s names the missing group %q", c.Name(), c.GroupID)
		}
	}
	for name := range commandGroups {
		if _, _, err := root.Find([]string{name}); err != nil {
			t.Errorf("commandGroups names %q, which is not a command: %v", name, err)
		}
	}

	var out bytes.Buffer
	root.SetOut(&out)
	t.Cleanup(func() { root.SetOut(nil) })
	if err := root.Help(); err != nil {
		t.Fatal(err)
	}
	help := out.String()
	last := -1
	for _, title := range []string{"Start here:", "Your lab:", "Game days:", "Advanced:", "Author:", "Additional Commands:"} {
		at := strings.Index(help, "\n"+title+"\n")
		if at < 0 {
			t.Fatalf("help has no %q heading:\n%s", title, help)
		}
		if at < last {
			t.Errorf("%q is out of order in the help:\n%s", title, help)
		}
		last = at
	}
	for _, line := range []string{"  path ", "  reset ", "  validate ", "  users ", "  challenge "} {
		if !strings.Contains(help, line) {
			t.Errorf("help does not list %q", strings.TrimSpace(line))
		}
	}
	if strings.Contains(help, "open-link") {
		t.Errorf("help lists the internal open-link command:\n%s", help)
	}
	// Each group holds the commands the help promises, in that order.
	sections := map[string]string{}
	for i, title := range []string{"Start here:", "Your lab:", "Game days:", "Advanced:", "Author:", "Additional Commands:"} {
		from := strings.Index(help, "\n"+title+"\n")
		to := len(help)
		if i < 5 {
			to = strings.Index(help, "\n"+[]string{"Your lab:", "Game days:", "Advanced:", "Author:", "Additional Commands:"}[i]+"\n")
		}
		sections[title] = help[from:to]
	}
	for _, g := range helpGroups {
		var listed []string
		for line := range strings.SplitSeq(sections[g.title], "\n") {
			if f := strings.Fields(line); len(f) > 0 && strings.HasPrefix(line, "  ") {
				listed = append(listed, f[0])
			}
		}
		if !slices.Equal(listed, g.commands) {
			t.Errorf("%s lists %v, want %v", g.title, listed, g.commands)
		}
	}
}

// A hidden command still runs.
func TestHiddenCommandsStillRun(t *testing.T) {
	r := newTerminal(t).run("open-link", "--help")
	if r.err != nil || !strings.Contains(r.stdout, "open-link") {
		t.Errorf("labctl open-link --help: err=%v\n%s%s", r.err, r.stdout, r.stderr)
	}
}

// `labctl` on its own prints the short screen: what it is, the first command,
// the most used ones and where the rest are, and needs no lab to do it.
func TestNoArgs_PrintsTheWelcomeScreen(t *testing.T) {
	tests := []struct {
		name string
		args []string
		want []string
		bad  []string
	}{
		{"no arguments", nil,
			[]string{"the platform engineering simulator", "New here? Run: labctl start", "labctl incident status", "labctl ui", "labctl help for everything"},
			[]string{"Usage:", "Flags:", "setup-tools"}},
		{"--help is the full help", []string{"--help"},
			[]string{"Start here:", "Advanced:", "setup-tools"},
			[]string{"Most used:"}},
	}
	groupCommands(rootCmd) // as Execute does
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			l := newTerminal(t)
			// No lab is needed for either.
			t.Chdir(t.TempDir())
			r := l.runNoProject(tt.args...)
			if r.err != nil {
				t.Fatalf("labctl %v failed: %v\n%s", tt.args, r.err, r.stderr)
			}
			for _, w := range tt.want {
				if !strings.Contains(r.stdout, w) {
					t.Errorf("labctl %v does not print %q:\n%s", tt.args, w, r.stdout)
				}
			}
			for _, b := range tt.bad {
				if strings.Contains(r.stdout, b) {
					t.Errorf("labctl %v prints %q:\n%s", tt.args, b, r.stdout)
				}
			}
			if lines := strings.Count(r.stdout, "\n"); tt.args == nil && lines > 15 {
				t.Errorf("the no-argument screen is %d lines; keep it short:\n%s", lines, r.stdout)
			}
		})
	}
}

// A mistyped command is still an error, with the usage.
func TestNoArgs_UnknownCommandStillFails(t *testing.T) {
	r := newTerminal(t).run("bogus")
	if r.err == nil || !strings.Contains(r.stderr, `unknown command "bogus"`) {
		t.Errorf("labctl bogus: err=%v\n%s", r.err, r.stderr)
	}
}

// A mistake in how a command was typed shows that command's usage; a command
// that was typed correctly and then failed does not bury its error under it.
func TestRoot_UsageIsShownOnlyForUsageMistakes(t *testing.T) {
	tests := []struct {
		name      string
		args      []string
		wantUsage string // "" means no usage text at all
		wantErr   string
	}{
		{"a missing argument", []string{"scenario", "verify"}, "labctl scenario verify [scenario-name]", "accepts 1 arg(s), received 0"},
		{"too many arguments", []string{"incident", "inject", "a", "b"}, "labctl incident inject [fault-name]", "accepts at most 1 arg(s), received 2"},
		{"an unknown flag", []string{"scenario", "up", "demo-scenario", "--bogus"}, "labctl scenario up [scenario-name]", "unknown flag: --bogus"},
		{"an unknown subcommand argument", []string{"challenge", "info"}, "labctl challenge info <name>", "accepts 1 arg(s), received 0"},
		{"a correct command that fails", []string{"scenario", "up", "ghost"}, "", `scenario "ghost" not found`},
		{"a correct command that fails before its engines load", []string{"runs", "logs", "ghost"}, "", "ghost"},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			r := newTerminal(t).run(tt.args...)
			if r.exitCode() != 1 {
				t.Fatalf("exit code = %d, want 1\nstdout:\n%s", r.exitCode(), r.stdout)
			}
			if !strings.Contains(r.stderr, tt.wantErr) {
				t.Errorf("stderr = %q, want it to say %q", r.stderr, tt.wantErr)
			}
			shown := strings.Contains(r.stderr, "Usage:")
			if tt.wantUsage == "" {
				if shown {
					t.Errorf("a runtime failure printed the usage text:\n%s", r.stderr)
				}
				return
			}
			if !shown || !strings.Contains(r.stderr, tt.wantUsage) {
				t.Errorf("stderr does not show the usage %q:\n%s", tt.wantUsage, r.stderr)
			}
		})
	}
}

func TestRoot_MigratesLegacyStateWithReadablePaths(t *testing.T) {
	l := labtest.New(t)
	l.Write(t, ".labctl/marker", "legacy")
	t.Chdir(l.Root)
	t.Setenv("SNOWOPS_HOME", filepath.Join(os.Getenv("HOME"), ".snowops"))

	var stdout, stderr bytes.Buffer
	oldOut, oldErr, oldArgs := rootCmd.OutOrStdout(), rootCmd.ErrOrStderr(), rootCmd.Flag("project-dir").Value.String()
	t.Cleanup(func() {
		rootCmd.SetOut(oldOut)
		rootCmd.SetErr(oldErr)
		_ = rootCmd.Flag("project-dir").Value.Set(oldArgs)
	})
	resetCommands(context.Background(), rootCmd)
	rootCmd.SetOut(&stdout)
	rootCmd.SetErr(&stderr)
	rootCmd.SetArgs([]string{"--project-dir", l.Root, "scenario", "list"})
	if err := rootCmd.ExecuteContext(context.Background()); err != nil {
		t.Fatalf("scenario list: %v\nstderr:\n%s", err, stderr.String())
	}
	if !strings.Contains(stderr.String(), "Moved the lab state from .labctl to ") {
		t.Fatalf("migration warning missing:\n%s", stderr.String())
	}
	if strings.Contains(stderr.String(), l.Root) || strings.Contains(stderr.String(), l.Home) {
		t.Errorf("migration warning leaked an account-specific path:\n%s", stderr.String())
	}
}

// Every golden transcript belongs to a test. One left behind by a renamed or
// deleted test would be reviewed and updated for nothing.
func TestGoldenTranscripts_EachBelongsToATest(t *testing.T) {
	sources, err := filepath.Glob("*_test.go")
	if err != nil {
		t.Fatal(err)
	}
	var code strings.Builder
	for _, src := range sources {
		data, err := os.ReadFile(src)
		if err != nil {
			t.Fatal(err)
		}
		code.Write(data)
	}
	goldens, err := filepath.Glob(filepath.Join("testdata", "golden", "*.txt"))
	if err != nil {
		t.Fatal(err)
	}
	if len(goldens) == 0 {
		t.Fatal("no golden transcripts found under testdata/golden")
	}
	for _, g := range goldens {
		name := strings.TrimSuffix(filepath.Base(g), ".txt")
		if !strings.Contains(code.String(), `"`+name+`"`) {
			t.Errorf("%s is not written by any test: delete it, or restore the test that owns it", g)
		}
	}
}

// --verbose reaches scripts as LABCTL_VERBOSE=1, both through the run engine
// and through the web UI's executor, so scripts keep the output they trim by
// default (platform/_lib/helm.sh).
func TestVerbose_ReachesScripts(t *testing.T) {
	for _, tc := range []struct {
		args []string
		want string
	}{
		{[]string{"scenario", "up", "drill"}, ""},
		{[]string{"scenario", "up", "drill", "--verbose"}, "1"},
	} {
		t.Run(strings.Join(tc.args, " "), func(t *testing.T) {
			t.Setenv("LABCTL_VERBOSE", "")
			l := newTerminal(t)
			writeDrill(t, l)
			l.Write(t, "scenarios/drill/setup.sh", "#!/usr/bin/env bash\necho \"${LABCTL_VERBOSE:-}\" >\"$(dirname \"$0\")/VERBOSE\"\n")
			l.mustRun(tc.args...)

			data, err := os.ReadFile(filepath.Join(l.Root, "scenarios/drill/VERBOSE"))
			if err != nil {
				t.Fatalf("the setup script did not run: %v", err)
			}
			if got := strings.TrimSpace(string(data)); got != tc.want {
				t.Errorf("setup script saw LABCTL_VERBOSE=%q, want %q", got, tc.want)
			}
			if got := scriptExec.GetEnv("LABCTL_VERBOSE"); got != tc.want {
				t.Errorf("web UI executor has LABCTL_VERBOSE=%q, want %q", got, tc.want)
			}
		})
	}
}
