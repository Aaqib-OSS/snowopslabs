// SPDX-License-Identifier: Apache-2.0

package incident

import (
	"context"
	"encoding/json"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/snowops-oss/snowopslabs/internal/executor"
	"github.com/snowops-oss/snowopslabs/internal/results"
)

func TestRound_NoneBeforeTheFirstInject(t *testing.T) {
	e, _ := testEngine(t, "fault-a")
	round, err := e.Round()
	if err != nil || round != nil {
		t.Fatalf("Round() = %+v, %v; want nil, nil", round, err)
	}
}

func TestRound_FollowsARoundFromInjectToThePassingCheck(t *testing.T) {
	e, root := testEngine(t, "fault-a")
	ex := executor.New(root)
	ctx := context.Background()
	if _, err := e.Inject("fault-a", ex, false, true); err != nil {
		t.Fatal(err)
	}
	if _, err := e.NextHint(); err != nil {
		t.Fatal(err)
	}
	for _, user := range []string{"pat", "quinn"} {
		if _, err := e.Status(ctx, testRunner(), user); err != nil {
			t.Fatalf("Status as %s: %v", user, err)
		}
	}

	round, err := e.Round()
	if err != nil || round == nil {
		t.Fatalf("Round() = %+v, %v", round, err)
	}
	if !round.Running || round.Fault != "fault-a" || !round.Silent || round.App != "go-api" {
		t.Errorf("running round = %+v, want fault-a, silent, on go-api", round)
	}
	if round.HintsRevealed != 1 || round.HintsTotal != 3 {
		t.Errorf("hints = %d of %d, want 1 of 3", round.HintsRevealed, round.HintsTotal)
	}
	if !round.EndedAt.IsZero() || round.Outcome != "" {
		t.Errorf("a running round has endedAt %v and outcome %q", round.EndedAt, round.Outcome)
	}
	if len(round.Checks) != 2 {
		t.Fatalf("checks = %+v, want two", round.Checks)
	}
	for i, user := range []string{"pat", "quinn"} {
		c := round.Checks[i]
		if c.User != user || c.Pass || c.At.Before(round.InjectedAt) {
			t.Errorf("check %d = %+v, want a failed check by %s after the inject", i, c, user)
		}
	}

	os.Remove(filepath.Join(root, "incidents", "fault-a", "BROKEN"))
	if res, err := e.Status(ctx, testRunner(), "pat"); err != nil || !res.Resolved {
		t.Fatalf("Status after the fix = %+v, %v", res, err)
	}

	round, err = e.Round()
	if err != nil || round == nil {
		t.Fatalf("Round() after the fix = %+v, %v", round, err)
	}
	if round.Running || round.Fault != "fault-a" || !round.Silent || round.Outcome != results.OutcomeResolved || round.EndedAt.IsZero() {
		t.Errorf("ended round = %+v, want fault-a resolved with an end time", round)
	}
	if round.HintsRevealed != 1 || round.HintsTotal != 3 {
		t.Errorf("ended round hints = %d of %d, want 1 of 3", round.HintsRevealed, round.HintsTotal)
	}
	if len(round.Checks) != 3 || !round.Checks[2].Pass || round.Checks[2].User != "pat" || round.Checks[0].Pass {
		t.Errorf("ended round checks = %+v, want two failed and pat's passing one", round.Checks)
	}
}

func TestRound_EndedByResolveKeepsItsChecks(t *testing.T) {
	e, root := testEngine(t, "fault-a")
	ex := executor.New(root)
	if _, err := e.Inject("fault-a", ex, false, false); err != nil {
		t.Fatal(err)
	}
	if _, err := e.Status(context.Background(), testRunner(), "pat"); err != nil {
		t.Fatal(err)
	}
	if _, err := e.Resolve("", ex, "olive"); err != nil {
		t.Fatal(err)
	}
	round, err := e.Round()
	if err != nil || round == nil {
		t.Fatalf("Round() = %+v, %v", round, err)
	}
	if round.Running || round.Outcome != results.OutcomeAutoResolved {
		t.Errorf("round = %+v, want one ended by resolve", round)
	}
	if len(round.Checks) != 1 || round.Checks[0].User != "pat" || round.Checks[0].Pass {
		t.Errorf("checks = %+v, want pat's failed check", round.Checks)
	}
}

// A round recorded before checks were kept has no list; the answer still
// carries an empty one.
func TestRound_AnOlderRecordHasNoChecks(t *testing.T) {
	e, root := testEngine(t, "fault-a")
	ex := executor.New(root)
	if _, err := e.Inject("fault-a", ex, false, false); err != nil {
		t.Fatal(err)
	}
	if _, err := e.Resolve("", ex, ""); err != nil {
		t.Fatal(err)
	}
	round, err := e.Round()
	if err != nil || round == nil || round.Checks == nil || len(round.Checks) != 0 {
		t.Fatalf("Round() = %+v, %v; want an ended round with an empty check list", round, err)
	}
}

// A check cut off by its caller, such as a closed browser tab, says nothing
// about the lab, so it is not in the list. One that passed before the caller
// left did finish, and it ends the round.
func TestStatus_RecordsOnlyAFinishedCheck(t *testing.T) {
	// statusCutOff runs Status with a check that answers err just after the
	// caller is gone.
	statusCutOff := func(t *testing.T, e *Engine, err error) *StatusResult {
		t.Helper()
		ctx, cancel := context.WithCancel(context.Background())
		defer cancel()
		runner := testRunner()
		runner.Exec = func(context.Context, string, ...string) (string, error) {
			cancel()
			return "", err
		}
		res, statusErr := e.Status(ctx, runner, "pat")
		if statusErr != nil {
			t.Fatal(statusErr)
		}
		return res
	}

	t.Run("cut off", func(t *testing.T) {
		e, root := testEngine(t, "fault-a")
		if _, err := e.Inject("fault-a", executor.New(root), false, false); err != nil {
			t.Fatal(err)
		}
		if res := statusCutOff(t, e, context.Canceled); res.Resolved {
			t.Fatalf("Status = %+v, want not resolved", res)
		}
		round, err := e.Round()
		if err != nil || round == nil || !round.Running {
			t.Fatalf("Round() = %+v, %v; want the round still running", round, err)
		}
		if len(round.Checks) != 0 {
			t.Errorf("checks = %+v, want none", round.Checks)
		}
	})
	t.Run("passed first", func(t *testing.T) {
		e, root := testEngine(t, "fault-a")
		if _, err := e.Inject("fault-a", executor.New(root), false, false); err != nil {
			t.Fatal(err)
		}
		if res := statusCutOff(t, e, nil); !res.Resolved {
			t.Fatalf("Status = %+v, want resolved", res)
		}
		round, err := e.Round()
		if err != nil || round == nil || round.Running {
			t.Fatalf("Round() = %+v, %v; want an ended round", round, err)
		}
		if len(round.Checks) != 1 || !round.Checks[0].Pass {
			t.Errorf("checks = %+v, want the passing one", round.Checks)
		}
	})
}

// revealDuringCheck is a detection script that reveals a hint while it runs,
// the way a teammate does during a slow check, and then exits with status.
func revealDuringCheck(t *testing.T, root, fault string, status int) {
	t.Helper()
	script := "#!/usr/bin/env bash\n" +
		"state=\"$(dirname \"$0\")/../../../.labctl/incidents/active.yaml\"\n" +
		"sed 's/^hintsRevealed: 0$/hintsRevealed: 1/' \"$state\" > \"$state.tmp\" && mv \"$state.tmp\" \"$state\"\n" +
		"exit " + string(rune('0'+status)) + "\n"
	path := filepath.Join(root, "incidents", fault, "checks", "resolved.sh")
	if err := os.WriteFile(path, []byte(script), 0o755); err != nil {
		t.Fatal(err)
	}
}

func TestStatus_KeepsAHintRevealedWhileTheCheckRan(t *testing.T) {
	t.Run("the check fails", func(t *testing.T) {
		e, root := testEngine(t, "fault-a")
		if _, err := e.Inject("fault-a", executor.New(root), false, false); err != nil {
			t.Fatal(err)
		}
		revealDuringCheck(t, root, "fault-a", 1)
		if _, err := e.Status(context.Background(), testRunner(), "pat"); err != nil {
			t.Fatal(err)
		}
		active, err := e.Active()
		if err != nil || active == nil {
			t.Fatalf("Active() = %+v, %v", active, err)
		}
		if active.HintsRevealed != 1 || len(active.Checks) != 1 {
			t.Errorf("active = %+v, want the hint and the check both recorded", active)
		}
	})
	t.Run("the check passes", func(t *testing.T) {
		e, root := testEngine(t, "fault-a")
		if _, err := e.Inject("fault-a", executor.New(root), false, false); err != nil {
			t.Fatal(err)
		}
		revealDuringCheck(t, root, "fault-a", 0)
		if res, err := e.Status(context.Background(), testRunner(), "pat"); err != nil || !res.Resolved {
			t.Fatalf("Status = %+v, %v", res, err)
		}
		recs, err := e.History()
		if err != nil || len(recs) != 1 {
			t.Fatalf("History() = %+v, %v", recs, err)
		}
		if recs[0].HintsUsed != 1 {
			t.Errorf("hintsUsed = %d, want the hint revealed during the check counted", recs[0].HintsUsed)
		}
	})
}

// The active record is sent to every participant, so the check list must not
// be part of its JSON.
func TestActiveJSONLeavesTheChecksOut(t *testing.T) {
	b, err := json.Marshal(Active{Fault: "fault-a", Checks: []CheckAttempt{{User: "pat"}}})
	if err != nil {
		t.Fatal(err)
	}
	if strings.Contains(string(b), "checks") || strings.Contains(string(b), "pat") {
		t.Errorf("JSON = %s, want no check list", b)
	}
}
