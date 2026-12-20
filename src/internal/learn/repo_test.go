// SPDX-License-Identifier: Apache-2.0

package learn

import (
	"os"
	"path/filepath"
	"strings"
	"testing"
)

// TestRepo_AllPathsValid validates every learn path in the repository's
// learn/ directory.  This runs in CI and fails if any path.yaml is broken.
func TestRepo_AllPathsValid(t *testing.T) {
	root := findRepoRoot(t)
	learnDir := filepath.Join(root, "learn")

	entries, err := os.ReadDir(learnDir)
	if os.IsNotExist(err) {
		t.Skip("learn/ directory not found - no paths to validate")
	}
	if err != nil {
		t.Fatalf("readdir learn/: %v", err)
	}

	e := New(learnDir, t.TempDir(), "")
	validated := 0
	for _, entry := range entries {
		if !entry.IsDir() {
			continue
		}
		name := entry.Name()
		t.Run(name, func(t *testing.T) {
			p, err := e.LoadPath(name)
			if err != nil {
				t.Errorf("invalid path %q: %v", name, err)
				return
			}
			// Check intro files actually exist.
			for i, m := range p.Modules {
				if m.Intro == "" {
					continue
				}
				introPath := filepath.Join(p.Dir(), m.Intro)
				if _, err := os.Stat(introPath); err != nil {
					t.Errorf("modules[%d].intro %q not found: %v", i, m.Intro, err)
				}
			}
			validated++
		})
	}
	if validated == 0 && len(entries) > 0 {
		t.Error("no valid paths found - check learn/ directory structure")
	}
}

// Every step of the on-call path says in one short sentence what it teaches,
// and its last step starts the challenge by name.
func TestRepo_OnCallPathSteps(t *testing.T) {
	e := New(filepath.Join(findRepoRoot(t), "learn"), t.TempDir(), "")
	p, err := e.LoadPath("kubernetes-on-call")
	if err != nil {
		t.Fatal(err)
	}
	for _, m := range p.Modules {
		if m.Why == "" {
			t.Errorf("module %q has no why", m.Name)
		}
		if n := len(strings.Fields(m.Why)); n >= 20 {
			t.Errorf("module %q why has %d words, want under 20", m.Name, n)
		}
	}
	last := p.Modules[len(p.Modules)-1]
	if last.Action.Type != "challenge" || last.Action.Ref != "on-call-shift" {
		t.Errorf("last module action = %+v, want challenge on-call-shift", last.Action)
	}
}

func TestRepo_NoPathUsesHiddenLifecycleCommands(t *testing.T) {
	root := findRepoRoot(t)
	e := New(filepath.Join(root, "learn"), t.TempDir(), "")
	paths, err := e.Paths()
	if err != nil {
		t.Fatal(err)
	}
	for _, p := range paths {
		for _, m := range p.Modules {
			for _, old := range []string{"labctl runtime up", "labctl init"} {
				if strings.Contains(m.Action.Ref, old) {
					t.Errorf("%s/%s runs %q: use labctl start", p.Name, m.Name, old)
				}
			}
		}
	}
}

func findRepoRoot(t *testing.T) string {
	t.Helper()
	dir, err := os.Getwd()
	if err != nil {
		t.Fatalf("getwd: %v", err)
	}
	for {
		if _, err := os.Stat(filepath.Join(dir, "learn")); err == nil {
			if _, err := os.Stat(filepath.Join(dir, "Makefile")); err == nil {
				return dir
			}
		}
		parent := filepath.Dir(dir)
		if parent == dir {
			t.Skip("repository root not found")
		}
		dir = parent
	}
}
