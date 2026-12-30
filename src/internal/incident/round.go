// SPDX-License-Identifier: Apache-2.0

package incident

// The facilitator's view of a round: what the active incident's record holds
// beyond what a participant is shown, and how the last round ended.

import (
	"encoding/json"
	"time"

	"github.com/snowops-oss/snowopslabs/internal/results"
)

// CheckAttempt is one run of the detection check during a round.
type CheckAttempt struct {
	At   time.Time `yaml:"at" json:"at"`
	User string    `yaml:"user" json:"user"`
	Pass bool      `yaml:"pass" json:"pass"`
}

// Round is one incident from inject to its end, as a facilitator follows it.
type Round struct {
	Fault      string    `json:"fault"`
	App        string    `json:"app,omitempty"`
	Silent     bool      `json:"silent"`
	Running    bool      `json:"running"`
	InjectedAt time.Time `json:"injectedAt"`
	// EndedAt and Outcome are set once the round has ended. Outcome is
	// results.OutcomeResolved when a check passed, and
	// results.OutcomeAutoResolved when resolve.sh ended the round.
	EndedAt       time.Time      `json:"endedAt,omitzero"`
	Outcome       string         `json:"outcome,omitempty"`
	HintsRevealed int            `json:"hintsRevealed"`
	HintsTotal    int            `json:"hintsTotal"`
	Checks        []CheckAttempt `json:"checks"`
}

// Round returns the active round, or the last round that ended when nothing
// is active, or nil when the lab has had no round.
func (e *Engine) Round() (*Round, error) {
	active, err := e.Active()
	if err != nil {
		return nil, err
	}
	if active != nil {
		return &Round{
			Fault:         active.Fault,
			App:           active.App,
			Silent:        active.Silent,
			Running:       true,
			InjectedAt:    active.InjectedAt,
			HintsRevealed: active.HintsRevealed,
			HintsTotal:    e.HintCount(active.Fault),
			Checks:        append([]CheckAttempt{}, active.Checks...),
		}, nil
	}
	recs, err := e.resultsStore().ByKind(results.KindIncident)
	if err != nil {
		return nil, err
	}
	if len(recs) == 0 {
		return nil, nil
	}
	last := recs[len(recs)-1]
	round := &Round{
		Fault:         last.Name,
		App:           last.Workload,
		InjectedAt:    last.StartedAt,
		EndedAt:       last.EndedAt,
		Outcome:       last.Outcome,
		HintsRevealed: last.HintsUsed,
		HintsTotal:    e.HintCount(last.Name),
		Checks:        checksFromMeta(last.Meta["checks"]),
	}
	round.Silent, _ = last.Meta["silent"].(bool)
	return round, nil
}

// checksFromMeta reads a run record's check list. Meta comes back from JSON
// as untyped values, so the list is decoded a second time into its own type.
// A record written before checks were kept has none.
func checksFromMeta(v any) []CheckAttempt {
	checks := []CheckAttempt{}
	if v == nil {
		return checks
	}
	data, err := json.Marshal(v)
	if err != nil {
		return checks
	}
	var decoded []CheckAttempt
	if err := json.Unmarshal(data, &decoded); err != nil || decoded == nil {
		return checks
	}
	return decoded
}

// recordCheck adds one check to the active incident's record and returns the
// record as saved. A check can run for half a minute, so the record is read
// again first: a hint revealed while the check ran stays counted. When the
// round is no longer the one the check started on, active is returned as is.
func (e *Engine) recordCheck(active *Active, c CheckAttempt) *Active {
	current, err := e.Active()
	if err != nil || current == nil || current.Fault != active.Fault || !current.InjectedAt.Equal(active.InjectedAt) {
		return active
	}
	current.Checks = append(current.Checks, c)
	// Best effort: a record that cannot be saved must not fail the check.
	_ = e.saveActive(current)
	return current
}
