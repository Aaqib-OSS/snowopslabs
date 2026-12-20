// SPDX-License-Identifier: Apache-2.0

package catalog

import (
	"os"
	"path/filepath"
	"strings"
	"testing"
)

// --- fixtures ---------------------------------------------------------------

const validScenario = `name: s1
displayName: Scenario One
components:
  - name: c1
    type: script
    script: run.sh
`

const validIncident = `name: i1
displayName: Incident One
category: workload
severity: low
target:
  namespace: ns
  workload: w
detection:
  name: resolved
  type: script
  script: resolved.sh
`

const validPath = `name: p1
displayName: Path One
modules:
  - name: m1
    action:
      type: scenario
      ref: s1
    check:
      name: chk
      type: script
      script: x.sh
`

const validChallenge = `name: ch1
displayName: Challenge One
setup:
  type: incident
  ref: i1
grading:
  useDetectionCheck: true
`

// faultFiles are the rest of a fault directory the loader needs next to
// fault.yaml: the contract files and validIncident's detection script.
var faultFiles = []string{"inject.sh", "resolve.sh", "hints.md", "solution.md", "resolved.sh"}

// write creates a content item file at <root>/<dir>/<name>/<file>. A fault.yaml
// also gets the faultFiles that are not there yet, so the fault meets the
// loader's contract unless a test removes one.
func write(t *testing.T, root, dir, name, file, body string) {
	t.Helper()
	itemDir := filepath.Join(root, dir, name)
	if err := os.MkdirAll(itemDir, 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(itemDir, file), []byte(body), 0o644); err != nil {
		t.Fatal(err)
	}
	if file != "fault.yaml" {
		return
	}
	for _, f := range faultFiles {
		path := filepath.Join(itemDir, f)
		if _, err := os.Stat(path); err == nil {
			continue
		}
		if err := os.WriteFile(path, []byte("x\n"), 0o644); err != nil {
			t.Fatal(err)
		}
	}
}

// validRoot builds a temp content root with one valid item of each kind that
// all cross-reference correctly.
func validRoot(t *testing.T) string {
	t.Helper()
	root := t.TempDir()
	write(t, root, "scenarios", "s1", "scenario.yaml", validScenario)
	write(t, root, "incidents", "i1", "fault.yaml", validIncident)
	write(t, root, "learn", "p1", "path.yaml", validPath)
	write(t, root, "challenges", "ch1", "challenge.yaml", validChallenge)
	return root
}

// findProblem returns the first problem whose message contains sub, or fails.
func findProblem(t *testing.T, ps []Problem, sub string) Problem {
	t.Helper()
	for _, p := range ps {
		if strings.Contains(p.Message, sub) {
			return p
		}
	}
	t.Fatalf("no problem containing %q; got %d problems: %v", sub, len(ps), ps)
	return Problem{}
}

// --- happy path -------------------------------------------------------------

func TestLoad_ValidContent(t *testing.T) {
	c, err := Load(validRoot(t))
	if err != nil {
		t.Fatal(err)
	}
	if !c.IsValid() {
		t.Fatalf("expected zero problems, got: %v", c.Problems())
	}
	want := map[Kind]int{KindScenario: 1, KindIncident: 1, KindPath: 1, KindChallenge: 1}
	for k, n := range want {
		if got := c.Counts()[k]; got != n {
			t.Errorf("count[%s] = %d, want %d", k, got, n)
		}
	}
	if _, ok := c.Scenario("s1"); !ok {
		t.Error("scenario s1 not indexed")
	}
	if _, ok := c.Incident("i1"); !ok {
		t.Error("incident i1 not indexed")
	}
	if src := c.Source(KindScenario, "s1"); !strings.HasSuffix(src, filepath.Join("scenarios", "s1", "scenario.yaml")) {
		t.Errorf("Source = %q, want it to point at the scenario file", src)
	}
}

func TestLoad_EmptyRoot(t *testing.T) {
	c, err := Load(t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	if !c.IsValid() {
		t.Errorf("empty root should be valid, got: %v", c.Problems())
	}
	if len(c.Scenarios()) != 0 {
		t.Error("expected no scenarios")
	}
}

// --- cross-reference --------------------------------------------------

func TestLoad_PathReferencesMissingScenario(t *testing.T) {
	root := t.TempDir()
	// A path that points at a scenario that does not exist.
	badPath := strings.Replace(validPath, "ref: s1", "ref: does-not-exist", 1)
	write(t, root, "learn", "p1", "path.yaml", badPath)

	c, _ := Load(root)
	p := findProblem(t, c.Problems(), "unknown scenario \"does-not-exist\"")
	if p.Kind != KindPath {
		t.Errorf("Kind = %s, want path", p.Kind)
	}
	if !strings.HasSuffix(p.File, filepath.Join("learn", "p1", "path.yaml")) {
		t.Errorf("File = %q, want the path.yaml", p.File)
	}
	if p.Line == 0 {
		t.Error("expected a non-zero line number naming the reference")
	}
}

func TestLoad_ChallengeReferencesMissingIncident(t *testing.T) {
	root := t.TempDir()
	bad := strings.Replace(validChallenge, "ref: i1", "ref: ghost", 1)
	write(t, root, "challenges", "ch1", "challenge.yaml", bad)

	c, _ := Load(root)
	p := findProblem(t, c.Problems(), "unknown incident \"ghost\"")
	if p.Line == 0 {
		t.Error("expected a line number for the bad ref")
	}
}

func TestLoad_UseDetectionCheckRequiresIncident(t *testing.T) {
	root := t.TempDir()
	write(t, root, "scenarios", "s1", "scenario.yaml", validScenario)
	// useDetectionCheck but setup is a scenario, which has no detection check.
	bad := "name: ch1\ndisplayName: C\nsetup:\n  type: scenario\n  ref: s1\ngrading:\n  useDetectionCheck: true\n"
	write(t, root, "challenges", "ch1", "challenge.yaml", bad)

	c, _ := Load(root)
	findProblem(t, c.Problems(), "requires setup.type: incident")
}

// --- naming + decode --------------------------------------------------------

func TestLoad_NameMustMatchDirectory(t *testing.T) {
	root := t.TempDir()
	// Directory is "s1" but the file declares name: other.
	write(t, root, "scenarios", "s1", "scenario.yaml", strings.Replace(validScenario, "name: s1", "name: other", 1))

	c, _ := Load(root)
	p := findProblem(t, c.Problems(), "must match its directory name")
	if p.Line == 0 {
		t.Error("expected the line of the mismatched name")
	}
}

func TestLoad_MalformedYAML(t *testing.T) {
	root := t.TempDir()
	write(t, root, "scenarios", "s1", "scenario.yaml", "name: s1\n  : : bad\n\t- oops")

	c, _ := Load(root)
	findProblem(t, c.Problems(), "YAML")
}

func TestLoad_InvalidScenarioComponent(t *testing.T) {
	root := t.TempDir()
	// helm component with no chart is invalid per scenario.Validate.
	bad := "name: s1\ndisplayName: S\ncomponents:\n  - name: c1\n    type: helm\n"
	write(t, root, "scenarios", "s1", "scenario.yaml", bad)

	c, _ := Load(root)
	findProblem(t, c.Problems(), "helm component requires chart")
}

// --- templates --------------------------------------------------------

func TestLoad_UnknownTemplateKeyIsAProblem(t *testing.T) {
	root := t.TempDir()
	// A check URL referencing a key the typed context does not define.
	bad := `name: s1
displayName: S
components:
  - name: c1
    type: script
    script: run.sh
checks:
  - name: reachable
    type: http
    url: "http://go-api.{{.Nope}}/health"
`
	write(t, root, "scenarios", "s1", "scenario.yaml", bad)

	c, _ := Load(root)
	p := findProblem(t, c.Problems(), "Nope")
	if p.Line == 0 {
		t.Error("expected the line of the bad template")
	}
}

func TestLoad_ValidTemplateResolves(t *testing.T) {
	root := t.TempDir()
	good := `name: s1
displayName: S
components:
  - name: c1
    type: script
    script: run.sh
checks:
  - name: reachable
    type: http
    url: "http://go-api.{{.IngressURLSuffix}}/health"
`
	write(t, root, "scenarios", "s1", "scenario.yaml", good)

	c, _ := Load(root)
	for _, p := range c.Problems() {
		if strings.Contains(p.Message, "template") {
			t.Errorf("unexpected template problem: %s", p)
		}
	}
}

// --- external roots / override ----------------------------------------

// The first root wins a name collision, the same as every engine, and the
// skipped item is a problem naming both files, so validate fails on it.
func TestLoad_FirstRootWinsAndCollisionIsAProblem(t *testing.T) {
	base := validRoot(t)
	ext := t.TempDir()
	write(t, ext, "scenarios", "s1", "scenario.yaml", strings.Replace(validScenario, "Scenario One", "Shadow", 1))

	c, _ := Load(base, ext)
	s, ok := c.Scenario("s1")
	if !ok || s.DisplayName != "Scenario One" {
		t.Fatalf("s1 = %+v, want the first root's copy", s)
	}
	if src := c.Source(KindScenario, "s1"); !strings.HasPrefix(src, base) {
		t.Errorf("Source = %q, want it under the first root", src)
	}
	var found bool
	for _, p := range c.Problems() {
		if strings.HasPrefix(p.File, ext) && strings.Contains(p.Message, "already provided by "+filepath.Join(base, "scenarios", "s1")) {
			found = true
		}
	}
	if !found || c.IsValid() {
		t.Fatalf("problems = %v, want the collision reported against the external file", c.Problems())
	}
}

// An item only in an extra root loads with no problem.
func TestLoad_ExtraRootAddsContent(t *testing.T) {
	base := validRoot(t)
	ext := t.TempDir()
	write(t, ext, "scenarios", "s9", "scenario.yaml", strings.Replace(validScenario, "name: s1", "name: s9", 1))
	c, _ := Load(base, ext)
	if _, ok := c.Scenario("s9"); !ok {
		t.Fatal("s9 from the extra root is missing")
	}
	for _, p := range c.Problems() {
		if strings.HasPrefix(p.File, ext) {
			t.Errorf("unexpected problem: %s", p)
		}
	}
}

func TestResolveRoots(t *testing.T) {
	proj := t.TempDir()
	ext := t.TempDir()
	missing := filepath.Join(t.TempDir(), "does-not-exist")

	sep := string(os.PathListSeparator)
	got := resolveRoots(proj, strings.Join([]string{ext, missing, "", ext}, sep))

	if len(got) != 2 {
		t.Fatalf("roots = %v, want [proj ext] (missing + blank + dup skipped)", got)
	}
	if got[0] != proj || got[1] != ext {
		t.Errorf("roots = %v, want proj first then ext", got)
	}
}

func TestResolveRoots_ProjectDedup(t *testing.T) {
	proj := t.TempDir()
	// Listing the project root again in the env must not duplicate it.
	got := resolveRoots(proj, proj)
	if len(got) != 1 {
		t.Errorf("roots = %v, want just the project root", got)
	}
}

// A fault the incident engine would refuse for a missing file is a problem,
// one per file, each naming the file it expects.
func TestLoad_IncidentMissingFilesAreProblems(t *testing.T) {
	root := validRoot(t)
	dir := filepath.Join(root, "incidents", "i1")
	write(t, root, "incidents", "i1", "fault.yaml", validIncident+"expectAlert: LabFaultDemo\n")
	for _, f := range []string{"hints.md", "solution.md", "resolved.sh"} {
		if err := os.Remove(filepath.Join(dir, f)); err != nil {
			t.Fatal(err)
		}
	}

	c, _ := Load(root)
	for _, tc := range []struct{ file, msg string }{
		{"hints.md", "fault contract violated: hints.md is missing (see incidents/README.md)"},
		{"solution.md", "fault contract violated: solution.md is missing (see incidents/README.md)"},
		{"resolved.sh", `detection script "resolved.sh" not found in the fault directory`},
		{filepath.Join("alerts", "rule.yaml"), `fault declares expectAlert "LabFaultDemo" but has no alerts/rule.yaml`},
	} {
		p := findProblem(t, c.Problems(), tc.msg)
		if p.Kind != KindIncident || p.Name != "i1" || p.File != filepath.Join(dir, tc.file) {
			t.Errorf("problem %q is %s/%s at %s, want incident/i1 at %s", tc.msg, p.Kind, p.Name, p.File, filepath.Join(dir, tc.file))
		}
	}
	if got := len(c.Problems()); got != 4 {
		t.Errorf("got %d problems, want 4: %v", got, c.Problems())
	}
}

func TestLoad_ChallengeRefsAreEachChecked(t *testing.T) {
	root := t.TempDir()
	write(t, root, "incidents", "i1", "fault.yaml", validIncident)
	refs := "name: ch1\ndisplayName: C\nsetup:\n  type: incident\n  refs: [i1, ghost]\ngrading:\n  useDetectionCheck: true\n"
	write(t, root, "challenges", "ch1", "challenge.yaml", refs)

	c, _ := Load(root)
	findProblem(t, c.Problems(), "unknown incident \"ghost\"")
	for _, p := range c.Problems() {
		if strings.Contains(p.Message, `"i1"`) {
			t.Errorf("the fault that exists was reported: %s", p.Message)
		}
	}
}

func TestLoad_PathChallengeActionIsChecked(t *testing.T) {
	for _, tc := range []struct {
		name, ref string
		wantProb  bool
	}{
		{"a challenge that exists", "ch1", false},
		{"a challenge that does not", "ghost", true},
	} {
		t.Run(tc.name, func(t *testing.T) {
			root := validRoot(t)
			p := strings.Replace(validPath, "type: scenario\n      ref: s1", "type: challenge\n      ref: "+tc.ref, 1)
			write(t, root, "learn", "p1", "path.yaml", p)
			c, _ := Load(root)
			var found bool
			for _, pr := range c.Problems() {
				if strings.Contains(pr.Message, "unknown challenge") {
					found = true
				}
			}
			if found != tc.wantProb {
				t.Errorf("unknown-challenge problem = %v, want %v; problems: %v", found, tc.wantProb, c.Problems())
			}
		})
	}
}
