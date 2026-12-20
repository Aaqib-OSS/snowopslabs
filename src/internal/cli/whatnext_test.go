// SPDX-License-Identifier: Apache-2.0

package cli

import (
	"bytes"
	"slices"
	"strings"
	"testing"

	"github.com/snowops-oss/snowopslabs/internal/labtest"
)

// The Next block after a fix: the path's next step when a path is active,
// else the gentlest unsolved incident, then the lightest scenario, then the
// web UI.
func TestChooseNext(t *testing.T) {
	oldReg := reg
	t.Cleanup(func() { reg = oldReg })
	reg = nil

	incidents := []incidentChoice{
		{name: "crashloop", level: "beginner", minutes: 15},
		{name: "oom-kill", level: "beginner", minutes: 10},
		{name: "probe", level: "intermediate", minutes: 20},
		{name: "deep", level: "advanced", minutes: 25},
	}
	scenarios := []scenarioChoice{
		{name: "observability", level: "advanced", missing: []string{"monitoring/metrics", "monitoring/grafana"}},
		{name: "promotion", level: "beginner", missing: []string{"monitoring/metrics"}},
		{name: "supply-chain", level: "advanced"},
	}
	solved := func(names ...string) []incidentChoice {
		out := slices.Clone(incidents)
		for i := range out {
			out[i].solved = slices.Contains(names, out[i].name)
		}
		return out
	}
	tests := []struct {
		name      string
		resolved  string
		path      *pathPosition
		incidents []incidentChoice
		scenarios []scenarioChoice
		want      []nextStep
	}{
		{
			name: "a fresh learner gets the shortest beginner incident", resolved: "crashloop",
			incidents: incidents, scenarios: scenarios,
			want: []nextStep{
				{"labctl incident inject oom-kill", "another incident, about 10 minutes"},
				{"labctl scenario up promotion", "a scenario: build and get graded (adds metrics)"},
				{"labctl ui", "the same in your browser"},
			},
		},
		{
			name: "solved incidents are skipped", resolved: "crashloop",
			incidents: solved("oom-kill"), scenarios: scenarios,
			want: []nextStep{
				{"labctl incident inject probe", "another incident, about 20 minutes"},
				{"labctl scenario up promotion", "a scenario: build and get graded (adds metrics)"},
				{"labctl ui", "the same in your browser"},
			},
		},
		{
			name: "every gentle incident solved", resolved: "probe",
			incidents: solved("crashloop", "oom-kill"), scenarios: nil,
			want: []nextStep{
				{"labctl incident inject --random", "another incident, picked at random"},
				{"labctl ui", "the same in your browser"},
			},
		},
		{
			name: "an active path comes first", resolved: "crashloop",
			path:      &pathPosition{name: "k8s-basics", step: 3, module: "Fix a bad probe"},
			incidents: incidents, scenarios: scenarios,
			want: []nextStep{
				{"labctl learn next k8s-basics", "step 3 of your path: Fix a bad probe"},
				{"labctl scenario up promotion", "a scenario: build and get graded (adds metrics)"},
				{"labctl ui", "the same in your browser"},
			},
		},
		{
			name: "a scenario the lab can run now", resolved: "crashloop",
			incidents: []incidentChoice{{name: "oom-kill", level: "beginner"}},
			scenarios: []scenarioChoice{{name: "observability", level: "advanced"}, {name: "promotion", level: "beginner"}},
			want: []nextStep{
				{"labctl incident inject oom-kill", "another incident"},
				{"labctl scenario up promotion", "a scenario: build and get graded"},
				{"labctl ui", "the same in your browser"},
			},
		},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			got := chooseNext(tt.resolved, tt.path, tt.incidents, tt.scenarios)
			if !slices.Equal(got, tt.want) {
				t.Errorf("chooseNext() =\n  %q\nwant\n  %q", got, tt.want)
			}
			var out bytes.Buffer
			printSteps(&out, got)
			if lines := strings.Count(out.String(), "\n"); lines > 6 {
				t.Errorf("the Next block is %d lines; keep it under 6:\n%s", lines, out.String())
			}
		})
	}
}

func TestChooseScenario_PrefersFewerPiecesAndGentlerLevels(t *testing.T) {
	tests := []struct {
		name      string
		choices   []scenarioChoice
		noGrafana bool
		want      string
	}{
		{"ready beats needing a piece at the same level",
			[]scenarioChoice{{name: "b", level: "intermediate", missing: []string{"x"}}, {name: "a", level: "intermediate"}}, false, "a"},
		{"a beginner with one piece beats a ready advanced one",
			[]scenarioChoice{{name: "adv", level: "advanced"}, {name: "beg", level: "beginner", missing: []string{"x"}}}, false, "beg"},
		{"ties go by name",
			[]scenarioChoice{{name: "zeta", level: "beginner"}, {name: "alpha", level: "beginner"}}, false, "alpha"},
		{"Grafana scenarios left out on request",
			[]scenarioChoice{{name: "dash", level: "beginner", grafana: true}, {name: "plain", level: "advanced"}}, true, "plain"},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			got, ok := chooseScenario(tt.choices, tt.noGrafana)
			if !ok || got.name != tt.want {
				t.Errorf("chooseScenario() = %q, %v; want %q", got.name, ok, tt.want)
			}
		})
	}
	if _, ok := chooseScenario(nil, false); ok {
		t.Error("chose a scenario from none")
	}
}

// `incident status` ends a resolved incident with the Next block, and an
// active learning path decides its first line.
func TestIncidentStatus_ResolvedShowsWhatNext(t *testing.T) {
	for _, tt := range []struct {
		name      string
		startPath bool
		want      string
	}{
		{"no path", false, "labctl incident inject --random"},
		{"a path in progress", true, "labctl learn next " + labtest.Path},
	} {
		t.Run(tt.name, func(t *testing.T) {
			l := newTerminal(t)
			if tt.startPath {
				l.mustRun("learn", "start", labtest.Path)
			}
			l.mustRun("incident", "inject", labtest.Fault)
			l.remove(faultMarker)
			r := l.mustRun("incident", "status")
			next := strings.Index(r.stdout, "\nNext:\n")
			if !strings.Contains(r.stdout, "RESOLVED") || next < 0 {
				t.Fatalf("no Next block after RESOLVED:\n%s", r.stdout)
			}
			block := r.stdout[next:]
			for _, w := range []string{tt.want, "labctl scenario up " + labtest.Scenario, "labctl ui"} {
				if !strings.Contains(block, w) {
					t.Errorf("the Next block does not suggest %q:\n%s", w, block)
				}
			}
			if strings.Index(r.stdout, "Tidying up") > next {
				t.Errorf("the Next block is not the ending:\n%s", r.stdout)
			}
		})
	}
}

// A path that is finished, or never started, is not active.
func TestActivePath(t *testing.T) {
	l := newTerminal(t)
	l.mustRun("status") // loads the lab
	if p := activePath(); p != nil {
		t.Errorf("activePath() = %+v before any path started", p)
	}
	l.mustRun("learn", "start", labtest.Path)
	if p := activePath(); p == nil || p.name != labtest.Path || p.step != 1 || p.module != "Step one" {
		t.Errorf("activePath() = %+v, want step 1 of %s", p, labtest.Path)
	}
}
