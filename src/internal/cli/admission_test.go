// SPDX-License-Identifier: Apache-2.0

package cli

import (
	"os"
	"path/filepath"
	"testing"

	"github.com/snowops-oss/snowopslabs/internal/config"
	"github.com/snowops-oss/snowopslabs/internal/scenario"
)

// The gate must know which scenarios are active, so a forced re-apply is not
// charged for the workloads it already runs.
func TestNewAdmissionGate_KnowsActiveScenarios(t *testing.T) {
	oldCfg, oldScenes := cfg, scenes
	t.Cleanup(func() { cfg, scenes = oldCfg, oldScenes })

	cfg = &config.Config{Profile: "k3d", ClusterName: "snowops", ProjectRoot: t.TempDir()}
	scenes = scenario.NewEngine(cfg.ProjectRoot, "test.local", "k3d")
	scenes.StateRoot = t.TempDir()
	stateDir := filepath.Join(scenes.StateRoot, "scenarios")
	if err := os.MkdirAll(stateDir, 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(stateDir, "llm-inference-serving.active"), []byte("active"), 0o600); err != nil {
		t.Fatal(err)
	}

	g := newAdmissionGate()
	if g == nil || g.IsActive == nil {
		t.Fatal("newAdmissionGate() left IsActive unset")
	}
	tests := []struct {
		name     string
		expected bool
	}{
		{name: "llm-inference-serving", expected: true},
		{name: "gateway-api-migration", expected: false},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			if got := g.IsActive(tt.name); got != tt.expected {
				t.Errorf("IsActive(%q) = %v, want %v", tt.name, got, tt.expected)
			}
		})
	}
}

func TestConfiguredAgents(t *testing.T) {
	oldCfg := cfg
	t.Cleanup(func() { cfg = oldCfg })
	tests := []struct {
		name     string
		input    string
		expected int
	}{
		{name: "set", input: "2", expected: 2},
		{name: "unset", input: "", expected: 1},
		{name: "not a number", input: "two", expected: 1},
		{name: "negative", input: "-1", expected: 1},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			cfg = &config.Config{Agents: tt.input}
			if got := configuredAgents(); got != tt.expected {
				t.Errorf("configuredAgents() = %d, want %d", got, tt.expected)
			}
		})
	}
}
