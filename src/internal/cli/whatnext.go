// SPDX-License-Identifier: Apache-2.0

package cli

import (
	"cmp"
	"context"
	"fmt"
	"io"
	"slices"

	"github.com/snowops-oss/snowopslabs/internal/incident"
	"github.com/snowops-oss/snowopslabs/internal/learn"
	"github.com/snowops-oss/snowopslabs/internal/workload"
	schema "github.com/snowops-oss/snowopslabs/pkg/scenario"
)

// nextStep is one line of a Next block: a command and why to run it.
type nextStep struct {
	command string
	why     string
}

// pathPosition is where the learner stands on the learning path they are
// working through.
type pathPosition struct {
	name   string
	step   int // 1-based number of the next module
	module string
}

// incidentChoice is an incident the Next block may suggest.
type incidentChoice struct {
	name    string
	level   string
	minutes int
	solved  bool
}

// scenarioChoice is a scenario the Next block may suggest, with the platform
// pieces this lab still lacks for it.
type scenarioChoice struct {
	name    string
	level   string
	missing []string
	grafana bool // it needs Grafana
}

// levelRank orders levels from the gentlest.
func levelRank(level string) int {
	if i := slices.Index(schema.Levels, level); i >= 0 {
		return i
	}
	return len(schema.Levels)
}

// chooseIncident picks the incident to suggest after resolved: the gentlest
// beginner or intermediate one not solved yet, shortest first, then by name.
// It returns false when every such incident is solved.
func chooseIncident(choices []incidentChoice, resolved string) (incidentChoice, bool) {
	var open []incidentChoice
	for _, c := range choices {
		if c.name == resolved || c.solved || levelRank(c.level) > 1 {
			continue
		}
		open = append(open, c)
	}
	if len(open) == 0 {
		return incidentChoice{}, false
	}
	slices.SortFunc(open, func(a, b incidentChoice) int {
		return cmp.Or(cmp.Compare(levelRank(a.level), levelRank(b.level)),
			cmp.Compare(a.minutes, b.minutes), cmp.Compare(a.name, b.name))
	})
	return open[0], true
}

// chooseScenario picks the scenario to suggest: the one with the fewest pieces
// to add, where each step of difficulty above beginner counts as one more
// piece, then by name. noGrafana leaves out scenarios that need Grafana.
func chooseScenario(choices []scenarioChoice, noGrafana bool) (scenarioChoice, bool) {
	var fit []scenarioChoice
	for _, c := range choices {
		if noGrafana && c.grafana {
			continue
		}
		fit = append(fit, c)
	}
	if len(fit) == 0 {
		return scenarioChoice{}, false
	}
	score := func(c scenarioChoice) int { return len(c.missing) + levelRank(c.level) }
	slices.SortFunc(fit, func(a, b scenarioChoice) int {
		return cmp.Or(cmp.Compare(score(a), score(b)), cmp.Compare(a.name, b.name))
	})
	return fit[0], true
}

// scenarioStep is the Next line for a scenario.
func scenarioStep(c scenarioChoice) nextStep {
	why := "a scenario: build and get graded"
	if len(c.missing) > 0 {
		why += " (adds " + pieceTitles(c.missing) + ")"
	}
	return nextStep{"labctl scenario up " + c.name, why}
}

// chooseNext is the Next block after resolved is fixed: the next step on the
// learner's path, or else another incident; a scenario; and the web UI.
func chooseNext(resolved string, path *pathPosition, incidents []incidentChoice, scenarios []scenarioChoice) []nextStep {
	var steps []nextStep
	switch c, ok := chooseIncident(incidents, resolved); {
	case path != nil:
		steps = append(steps, nextStep{"labctl learn next " + path.name,
			fmt.Sprintf("step %d of your path: %s", path.step, path.module)})
	case ok && c.minutes > 0:
		steps = append(steps, nextStep{"labctl incident inject " + c.name,
			fmt.Sprintf("another incident, about %d minutes", c.minutes)})
	case ok:
		steps = append(steps, nextStep{"labctl incident inject " + c.name, "another incident"})
	default:
		steps = append(steps, nextStep{"labctl incident inject --random", "another incident, picked at random"})
	}
	if c, ok := chooseScenario(scenarios, false); ok {
		steps = append(steps, scenarioStep(c))
	}
	return append(steps, nextStep{"labctl ui", "the same in your browser"})
}

// printSteps writes a Next block with the comments lined up.
func printSteps(out io.Writer, steps []nextStep) {
	width := 0
	for _, s := range steps {
		width = max(width, len(s.command))
	}
	fmt.Fprintln(out, "\nNext:")
	for _, s := range steps {
		fmt.Fprintf(out, "  %-*s   # %s\n", width, s.command, s.why)
	}
}

// printWhatNext prints the Next block after an incident is resolved.
func printWhatNext(ctx context.Context, out io.Writer, resolved string) {
	printSteps(out, chooseNext(resolved, activePath(), incidentChoices(), scenarioChoices(ctx)))
}

// activePath is the learning path the learner touched last and has not
// finished, or nil when there is none.
func activePath() *pathPosition {
	eng := learnEngine()
	paths, err := eng.Paths()
	if err != nil {
		return nil
	}
	var best *pathPosition
	latest := ""
	for _, p := range paths {
		prog, err := eng.Progress(p.Name)
		if err != nil || prog == nil {
			continue
		}
		idx := learn.NextModuleIdx(p, prog)
		if idx < 0 || prog.LastUpdatedAt < latest {
			continue
		}
		latest = prog.LastUpdatedAt
		best = &pathPosition{name: p.Name, step: idx + 1, module: p.Modules[idx].DisplayName}
	}
	return best
}

// incidentChoices is every incident the lab can inject without a scenario or
// a platform piece beyond the ingress, with whether the learner has fixed it
// by hand before.
func incidentChoices() []incidentChoice {
	solved := map[string]bool{}
	if recs, err := incEng.History(); err == nil {
		for _, r := range recs {
			if r.ResolvedBy == "manual" {
				solved[r.Fault] = true
			}
		}
	}
	var out []incidentChoice
	for _, f := range incEng.List() {
		if !lightIncident(f) {
			continue
		}
		out = append(out, incidentChoice{name: f.Name, level: f.Level, minutes: f.Minutes, solved: solved[f.Name]})
	}
	return out
}

// lightIncident reports whether a fault needs no scenario and no platform
// piece beyond the ingress, so it runs on any lab.
func lightIncident(f *incident.Fault) bool {
	if len(f.Prerequisites.Scenarios) > 0 {
		return false
	}
	for _, p := range f.Prerequisites.Platform {
		if p != "ingress" {
			return false
		}
	}
	return true
}

// scenarioChoices is every inactive scenario that can run alongside others
// on the bound app, with the platform pieces this lab lacks for it.
func scenarioChoices(ctx context.Context) []scenarioChoice {
	installed := map[string]bool{}
	var out []scenarioChoice
	for _, s := range scenes.List() {
		if s.Active || s.Requirements.Exclusive || !hasCapabilities(s.Prerequisites.Capabilities) {
			continue
		}
		out = append(out, scenarioChoice{
			name:    s.Name,
			level:   s.Level,
			missing: missingPlatform(ctx, s.Prerequisites.Platform, installed),
			grafana: slices.Contains(s.Prerequisites.Platform, "monitoring/grafana"),
		})
	}
	return out
}

// hasCapabilities reports whether the bound app has every named capability.
func hasCapabilities(names []string) bool {
	for _, name := range names {
		c, err := workload.ParseCapability(name)
		if err != nil || !scenes.Contract.Has(c) {
			return false
		}
	}
	return true
}
