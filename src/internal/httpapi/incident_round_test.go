// SPDX-License-Identifier: Apache-2.0

package httpapi

import (
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
)

// roundAnswer is GET /incidents/round as a client reads it.
type roundAnswer struct {
	Round *struct {
		Fault         string `json:"fault"`
		Silent        bool   `json:"silent"`
		Running       bool   `json:"running"`
		Outcome       string `json:"outcome"`
		HintsRevealed int    `json:"hintsRevealed"`
		HintsTotal    int    `json:"hintsTotal"`
		Checks        []struct {
			User string `json:"user"`
			Pass bool   `json:"pass"`
		} `json:"checks"`
	} `json:"round"`
}

func readRound(t *testing.T, w *httptest.ResponseRecorder) roundAnswer {
	t.Helper()
	if w.Code != http.StatusOK {
		t.Fatalf("GET /incidents/round = %d: %s", w.Code, w.Body)
	}
	var a roundAnswer
	if err := json.Unmarshal(w.Body.Bytes(), &a); err != nil {
		t.Fatalf("the round is not JSON: %v\nbody: %s", err, w.Body)
	}
	return a
}

// The facilitator reads the round, with the silent fault's name and every
// check. A participant is refused the route, and the answers a participant
// does get carry neither.
func TestIncidentRound_IsTheOperatorsAlone(t *testing.T) {
	s, operator, participant := newAuthedLab(t)

	if a := readRound(t, do(s, http.MethodGet, "/incidents/round", "", operator)); a.Round != nil {
		t.Fatalf("round before the first inject = %+v, want none", a.Round)
	}

	w := do(s, http.MethodPost, "/incidents/"+labFault+"/inject?app="+labApp+"&silent=true", "", operator)
	waitForJobs(t, s)
	if w.Code != http.StatusOK {
		t.Fatalf("silent inject = %d: %s", w.Code, w.Body)
	}
	if w := do(s, http.MethodPost, "/incidents/hint", "", participant); w.Code != http.StatusOK {
		t.Fatalf("hint = %d: %s", w.Code, w.Body)
	}
	status := do(s, http.MethodGet, "/incidents/status", "", participant)
	waitForJobs(t, s)
	if status.Code != http.StatusOK || !strings.Contains(status.Body.String(), `"resolved":false`) {
		t.Fatalf("the participant's check = %d: %s", status.Code, status.Body)
	}

	refused := do(s, http.MethodGet, "/incidents/round", "", participant)
	assertProblem(t, refused, http.StatusForbidden, "forbidden_role", apiPrefix+"/incidents/round")
	if strings.Contains(refused.Body.String(), labFault) {
		t.Errorf("the refusal names the silent fault: %s", refused.Body)
	}

	a := readRound(t, do(s, http.MethodGet, "/incidents/round", "", operator))
	if a.Round == nil || !a.Round.Running || a.Round.Fault != labFault || !a.Round.Silent {
		t.Fatalf("the operator's round = %+v, want the silent %s running", a.Round, labFault)
	}
	if a.Round.HintsRevealed != 1 || a.Round.HintsTotal < 1 {
		t.Errorf("hints = %d of %d, want 1 of the fault's hints", a.Round.HintsRevealed, a.Round.HintsTotal)
	}
	if len(a.Round.Checks) != 1 || a.Round.Checks[0].User != "pat" || a.Round.Checks[0].Pass {
		t.Errorf("checks = %+v, want pat's one failed check", a.Round.Checks)
	}

	// What the participant can read gives away neither the name nor the list.
	if strings.Contains(status.Body.String(), labFault) || strings.Contains(status.Body.String(), `"checks"`) {
		t.Errorf("the participant's status carries the fault name or the check list: %s", status.Body)
	}
	var list struct {
		Active map[string]any `json:"active"`
	}
	listed := do(s, http.MethodGet, "/incidents", "", participant)
	if err := json.Unmarshal(listed.Body.Bytes(), &list); err != nil {
		t.Fatalf("the incident list is not JSON: %v", err)
	}
	if list.Active["fault"] != hiddenFault {
		t.Errorf("the participant's active fault = %v, want %q", list.Active["fault"], hiddenFault)
	}
	if _, has := list.Active["checks"]; has {
		t.Errorf("the participant's active incident carries the check list: %v", list.Active)
	}

	// Ended with the escape hatch: the last round stays readable, with how it ended.
	if w := do(s, http.MethodPost, "/incidents/resolve", "", operator); w.Code != http.StatusOK {
		t.Fatalf("resolve = %d: %s", w.Code, w.Body)
	}
	waitForJobs(t, s)
	a = readRound(t, do(s, http.MethodGet, "/incidents/round", "", operator))
	if a.Round == nil || a.Round.Running || a.Round.Fault != labFault || a.Round.Outcome != "auto-resolved" {
		t.Fatalf("the round after resolve = %+v, want %s ended by resolve", a.Round, labFault)
	}
	if len(a.Round.Checks) != 1 || a.Round.HintsRevealed != 1 {
		t.Errorf("the ended round = %+v, want its one check and one hint kept", a.Round)
	}
}

// With login off there is no facilitator: the person at the keyboard may be
// running a silent drill alone, so the route keeps the name to itself.
func TestIncidentRound_LoginOffKeepsASilentFaultHidden(t *testing.T) {
	s := newContractLab(t)
	w := do(s, http.MethodPost, "/incidents/"+labFault+"/inject?app="+labApp+"&silent=true", "", nil)
	waitForJobs(t, s)
	if w.Code != http.StatusOK {
		t.Fatalf("silent inject = %d: %s", w.Code, w.Body)
	}
	got := do(s, http.MethodGet, "/incidents/round", "", nil)
	if a := readRound(t, got); a.Round == nil || a.Round.Fault != hiddenFault || !a.Round.Running {
		t.Errorf("round = %+v, want the running round with its name hidden", a.Round)
	}
	if strings.Contains(got.Body.String(), labFault) {
		t.Errorf("the round names the silent fault with login off: %s", got.Body)
	}

	// An incident that is not silent is named, as it is everywhere else.
	if w := do(s, http.MethodPost, "/incidents/resolve", "", nil); w.Code != http.StatusOK {
		t.Fatalf("resolve = %d: %s", w.Code, w.Body)
	}
	waitForJobs(t, s)
	if w := do(s, http.MethodPost, "/incidents/"+labFault+"/inject?app="+labApp, "", nil); w.Code != http.StatusOK {
		t.Fatalf("inject = %d: %s", w.Code, w.Body)
	}
	waitForJobs(t, s)
	if a := readRound(t, do(s, http.MethodGet, "/incidents/round", "", nil)); a.Round == nil || a.Round.Fault != labFault {
		t.Errorf("round = %+v, want %s named", a.Round, labFault)
	}
}
