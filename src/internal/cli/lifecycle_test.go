// SPDX-License-Identifier: Apache-2.0

package cli

import (
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/snowops-oss/snowopslabs/internal/labtest"
)

// Each command that start, teardown, reset and doctor replaced still runs,
// prints the command to use on stderr, and is left out of the help.
func TestReplacedCommands_PrintTheCommandToUse(t *testing.T) {
	tests := []struct {
		name string
		args []string
		want string
	}{
		{"init", []string{"init"}, "labctl init is now: labctl start --full\n"},
		{"init --lean", []string{"init", "--lean"}, "labctl init is now: labctl start\n"},
		{"lab up", []string{"lab", "up"}, "labctl lab up is now: labctl start\n"},
		{"lab down", []string{"lab", "down"}, "labctl lab down is now: labctl teardown\n"},
		{"lab reset", []string{"lab", "reset", "--yes"}, "labctl lab reset is now: labctl reset\n"},
		{"runtime up", []string{"runtime", "up"}, "labctl runtime up is now: labctl start\n"},
		{"runtime down", []string{"runtime", "down"}, "labctl runtime down is now: labctl teardown\n"},
		{"check tools", []string{"check", "tools"}, "labctl check tools is now: labctl doctor\n"},
		{"check cluster", []string{"check", "cluster"}, "labctl check cluster is now: labctl doctor\n"},
		{"check ingress", []string{"check", "ingress"}, "labctl check ingress is now: labctl doctor\n"},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			l := newTerminal(t)
			l.serveGrafana("OK")
			quickWaits(t)
			r := l.run(tt.args...)
			if !strings.Contains(r.stderr, tt.want) {
				t.Errorf("labctl %s does not print %q on stderr:\nstdout:\n%s\nstderr:\n%s", strings.Join(tt.args, " "), tt.want, r.stdout, r.stderr)
			}
			if strings.Contains(r.stdout, " is now: ") {
				t.Errorf("the notice is on stdout, where a script would read it:\n%s", r.stdout)
			}
			if r.err != nil && strings.Contains(r.stderr, "unknown command") {
				t.Errorf("labctl %s is no longer a command: %v", strings.Join(tt.args, " "), r.err)
			}
		})
	}
}

// The commands that moved are not in the help, and the ones that did not
// move still are.
func TestReplacedCommands_AreHiddenFromHelp(t *testing.T) {
	groupCommands(rootCmd)
	l := newTerminal(t)
	for _, tt := range []struct {
		args []string
		bad  []string
		good []string
	}{
		{[]string{"--help"}, []string{"\n  init ", "\n  check "}, []string{"\n  reset ", "\n  teardown ", "\n  doctor "}},
		{[]string{"lab", "--help"}, []string{"\n  up ", "\n  down ", "\n  reset "}, []string{"\n  snapshot ", "\n  snapshots ", "\n  restore ", "\n  delete ", "\n  status "}},
		{[]string{"runtime", "--help"}, []string{"\n  up ", "\n  down "}, []string{"\n  status "}},
	} {
		r := l.runNoProject(tt.args...)
		for _, b := range tt.bad {
			if strings.Contains(r.stdout, b) {
				t.Errorf("labctl %v lists %q:\n%s", tt.args, strings.TrimSpace(b), r.stdout)
			}
		}
		for _, g := range tt.good {
			if !strings.Contains(r.stdout, g) {
				t.Errorf("labctl %v does not list %q:\n%s", tt.args, strings.TrimSpace(g), r.stdout)
			}
		}
	}
}

// `labctl start --full` builds the lab with metrics and Grafana; plain start
// leaves them out.
func TestStart_Full(t *testing.T) {
	addFault := func(l *terminal) {
		addStartFault(t, l, defaultStartFault, "CrashLoop: demo", "demo-app keeps restarting")
	}
	t.Run("--full installs Grafana", func(t *testing.T) {
		l := newTerminal(t)
		addFault(l)
		l.serveGrafana("OK")
		quickWaits(t)
		r := l.mustRun("start", "--full")
		for _, want := range []string{"installing grafana", "installing prometheus", "Your first incident"} {
			if !strings.Contains(r.stdout, want) {
				t.Errorf("start --full does not print %q:\n%s", want, r.stdout)
			}
		}
		if strings.Contains(r.stdout, "The lab is already running") {
			t.Errorf("start --full skipped the build on a running cluster:\n%s", r.stdout)
		}
	})
	t.Run("plain start leaves Grafana out", func(t *testing.T) {
		l := newTerminal(t)
		addFault(l)
		r := l.mustRun("start")
		if strings.Contains(r.stdout, "installing grafana") {
			t.Errorf("start installed Grafana:\n%s", r.stdout)
		}
	})
	t.Run("--full is in the help", func(t *testing.T) {
		r := newTerminal(t).mustRun("start", "--help")
		if !strings.Contains(r.stdout, "--full") {
			t.Errorf("start --help does not list --full:\n%s", r.stdout)
		}
	})
}

// `labctl reset` keeps the cluster: it says what stays and what goes, asks,
// undoes the incident, removes the extra apps and the scenario, and leaves
// the app start builds.
func TestReset_KeepsTheClusterAndWhatStartBuilds(t *testing.T) {
	l := newTerminal(t)
	l.mustRun("scenario", "up", labtest.Scenario)
	l.mustRun("incident", "inject", labtest.Fault)
	l.stdin = "yes\n"

	r := l.mustRun("reset")
	for _, want := range []string{
		"Reset keeps the cluster, the ingress and the go-api app, which is what labctl start builds.",
		"Reset removes:", "the active incident demo-fault (undone first)", "scenario demo-scenario (deactivated)",
		"the demo-app app", "Type 'yes' to continue",
		"The lab is back to what labctl start builds.",
	} {
		if !strings.Contains(r.stdout, want) {
			t.Errorf("reset does not print %q:\n%s", want, r.stdout)
		}
	}
	for _, bad := range []string{"cluster down", "deploy destroy go-api", "cluster up"} {
		if strings.Contains(r.stdout, bad) {
			t.Errorf("reset printed %q, but it keeps the cluster and the go-api app:\n%s", bad, r.stdout)
		}
	}
	if !strings.Contains(r.stdout, "deploy destroy demo-app") {
		t.Errorf("reset did not remove the extra app:\n%s", r.stdout)
	}
	if l.exists(faultMarker) {
		t.Error("reset left the incident applied to the app it keeps")
	}
	if st := l.mustRun("scenario", "status", labtest.Scenario); !strings.Contains(st.stdout, "inactive") {
		t.Errorf("reset left the scenario active:\n%s", st.stdout)
	}
	if st := l.mustRun("incident", "status"); !strings.Contains(st.stdout, "No incident is active") {
		t.Errorf("reset left an incident active:\n%s", st.stdout)
	}
}

// A reset that is not confirmed changes nothing, and --yes does not ask.
func TestReset_Confirmation(t *testing.T) {
	tests := []struct {
		name      string
		stdin     string
		args      []string
		wantAsked bool
		wantReset bool
	}{
		{"no", "no\n", nil, true, false},
		{"end of input", "", nil, true, false},
		{"yes", "yes\n", nil, true, true},
		{"--yes", "", []string{"--yes"}, false, true},
		{"-y", "", []string{"-y"}, false, true},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			l := newTerminal(t)
			l.mustRun("scenario", "up", labtest.Scenario)
			l.stdin = tt.stdin
			r := l.mustRun(append([]string{"reset"}, tt.args...)...)
			if asked := strings.Contains(r.stdout, "Type 'yes' to continue"); asked != tt.wantAsked {
				t.Errorf("asked = %v, want %v:\n%s", asked, tt.wantAsked, r.stdout)
			}
			st := l.mustRun("scenario", "status", labtest.Scenario)
			if reset := strings.Contains(st.stdout, "inactive"); reset != tt.wantReset {
				t.Errorf("reset happened = %v, want %v:\n%s", reset, tt.wantReset, st.stdout)
			}
			if !tt.wantReset && !strings.Contains(r.stdout, "Aborted.") {
				t.Errorf("a refused reset does not say Aborted.:\n%s", r.stdout)
			}
		})
	}
}

// The first reset without --rebuild says it changed, once.
func TestReset_NoticeShowsOnce(t *testing.T) {
	l := newTerminal(t)
	first := l.mustRun("reset", "--yes")
	if !strings.Contains(first.stderr, resetNotice) {
		t.Errorf("the first reset does not say it now keeps the cluster:\n%s", first.stderr)
	}
	second := l.mustRun("reset", "--yes")
	if strings.Contains(second.stderr, resetNotice) {
		t.Errorf("the second reset repeats the notice:\n%s", second.stderr)
	}
}

// helmReleasesDeployed makes the cluster answer as if every Helm release were
// deployed until the cluster is deleted, which is how a lab built with metrics
// and Grafana looks to a rebuild.
func helmReleasesDeployed(t *testing.T, l *terminal) {
	t.Helper()
	gone := filepath.Join(l.Root, "CLUSTER_GONE")
	l.Write(t, "runtimes/k3d/down.sh", "#!/usr/bin/env bash\ntouch '"+gone+"'\necho cluster down\n")
	if err := os.Rename(filepath.Join(l.Bin, "kubectl"), filepath.Join(l.Bin, "kubectl.base")); err != nil {
		t.Fatal(err)
	}
	l.Stub(t, "kubectl", "#!/bin/sh\ncase \"$*\" in *owner=helm*) [ -f '"+gone+"' ] || echo 'sh.helm.release.v1.x.v1 helm.sh/release.v1 1 1d'; exit 0 ;; esac\nexec \"$(dirname \"$0\")/kubectl.base\" \"$@\"\n")
}

// --rebuild deletes the cluster and builds it again, as reset used to, and
// does not print the notice. A lab that had Grafana is rebuilt with it, and a
// lean one stays lean.
func TestReset_Rebuild(t *testing.T) {
	for _, tt := range []struct {
		name     string
		full     bool
		wantFull bool
	}{
		{"a lean lab stays lean", false, false},
		{"a full lab gets Grafana back", true, true},
	} {
		t.Run(tt.name, func(t *testing.T) {
			l := newTerminal(t)
			l.serveGrafana("OK")
			quickWaits(t)
			if tt.full {
				helmReleasesDeployed(t, l)
			}
			r := l.mustRun("reset", "--rebuild", "--yes")
			down, up := strings.Index(r.stdout, "cluster down"), strings.Index(r.stdout, "cluster up")
			if down < 0 || up < down || !strings.Contains(r.stdout, "=== Lab is up ===") {
				t.Errorf("reset --rebuild does not tear down, then build, then report the lab up:\n%s", r.stdout)
			}
			if strings.Contains(r.stderr, resetNotice) {
				t.Errorf("reset --rebuild prints the notice about the new meaning:\n%s", r.stderr)
			}
			if got := strings.Contains(r.stdout, "Grafana:"); got != tt.wantFull {
				t.Errorf("the rebuilt lab has Grafana = %v, want %v:\n%s", got, tt.wantFull, r.stdout)
			}
		})
	}
}

// reset takes no arguments and reads the cluster first.
func TestReset_Failures(t *testing.T) {
	l := newTerminal(t)
	if r := l.run("reset", "now"); r.err == nil {
		t.Error("reset accepted an argument")
	}
	l.clusterDown()
	r := l.run("reset", "--yes")
	if r.err == nil || !strings.Contains(r.stderr, "cannot reach the cluster") {
		t.Errorf("reset on a cluster that does not answer should stop and say so, got err=%v\n%s", r.err, r.stderr)
	}
}
