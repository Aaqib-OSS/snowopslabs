// SPDX-License-Identifier: Apache-2.0

package traffic

import (
	"context"
	"encoding/json"
	"fmt"
	"strconv"
	"strings"

	"github.com/snowops-oss/snowopslabs/internal/k8s"
)

// Namespace is where start.sh runs the generator. The scripts read
// TRAFFIC_NAMESPACE, which labctl never sets, so it is always this one.
const Namespace = "traffic"

// The states of a traffic run, named as `labctl traffic status` names them.
const (
	StateNone      = "none"
	StateRunning   = "running"
	StateCompleted = "completed"
	StateFailed    = "failed"
)

// Run is the generator as one read of its traffic-k6 Job shows it. When no
// Job exists only State is set.
type Run struct {
	State     string `json:"state"`
	Profile   string `json:"profile,omitempty"`
	RPS       int    `json:"rps,omitempty"`
	Target    string `json:"target,omitempty"`
	StartedAt string `json:"startedAt,omitempty"`
}

// ReadRun reads the traffic-k6 Job once and derives every field from that one
// answer, as status.sh does: the Job carries ttlSecondsAfterFinished, so a
// second read can find it gone. It reads the cluster directly, not through a
// recorded run, so a caller can poll it. A missing Job or namespace is
// StateNone; a cluster that does not answer is an error.
func ReadRun(ctx context.Context) (Run, error) {
	out, err := k8s.RunKubectl(ctx, "get", "job", "traffic-k6", "-n", Namespace, "-o", "json", "--ignore-not-found")
	if err != nil {
		return Run{}, fmt.Errorf("reading the traffic job: %w", err)
	}
	if strings.TrimSpace(out) == "" {
		return Run{State: StateNone}, nil
	}
	var job struct {
		Metadata struct {
			Labels map[string]string `json:"labels"`
		} `json:"metadata"`
		Spec struct {
			Template struct {
				Spec struct {
					Containers []struct {
						Env []struct {
							Name  string `json:"name"`
							Value string `json:"value"`
						} `json:"env"`
					} `json:"containers"`
				} `json:"spec"`
			} `json:"template"`
		} `json:"spec"`
		Status struct {
			StartTime string `json:"startTime"`
			Succeeded int    `json:"succeeded"`
			Failed    int    `json:"failed"`
		} `json:"status"`
	}
	if err := json.Unmarshal([]byte(out), &job); err != nil {
		return Run{}, fmt.Errorf("parsing the traffic job: %w", err)
	}

	// start.sh sets backoffLimit 0, so one failed pod fails the run.
	run := Run{State: StateRunning, Profile: job.Metadata.Labels["traffic-profile"], StartedAt: job.Status.StartTime}
	switch {
	case job.Status.Failed > 0:
		run.State = StateFailed
	case job.Status.Succeeded > 0:
		run.State = StateCompleted
	}
	for _, c := range job.Spec.Template.Spec.Containers {
		for _, e := range c.Env {
			switch e.Name {
			case "TRAFFIC_RPS":
				if n, err := strconv.Atoi(e.Value); err == nil {
					run.RPS = n
				}
			case "TRAFFIC_TARGET":
				run.Target = e.Value
			}
		}
	}
	return run, nil
}
