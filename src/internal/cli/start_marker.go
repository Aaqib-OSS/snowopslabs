// SPDX-License-Identifier: Apache-2.0

package cli

import (
	"context"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"time"

	"github.com/snowops-oss/snowopslabs/internal/incident"
	"github.com/snowops-oss/snowopslabs/internal/runowner"
)

// startMarkerFile is the file a running `labctl start` keeps locked in the
// lab state directory. A start that completes removes it, so one that is there
// and unlocked belongs to a start that failed or was cut short.
const startMarkerFile = "start.lock"

// errStartRunning is returned to a second `labctl start` on the same lab.
var errStartRunning = errors.New("labctl start is already running in another terminal.\nWait for its brief there, or stop it with Ctrl-C and run 'labctl start' again")

// startMarker is the lock one `labctl start` holds.
type startMarker struct {
	lock *runowner.Lock
	path string
}

// markStart records that `labctl start` is running, for `labctl incident
// status` in another terminal.
func markStart(ctx context.Context, stateDir string) (*startMarker, error) {
	if err := os.MkdirAll(stateDir, 0o755); err != nil { //nolint:gosec // the lab state directory, readable like the rest of it
		return nil, fmt.Errorf("creating the lab state directory: %w", err)
	}
	path := filepath.Join(stateDir, startMarkerFile)
	lock, err := runowner.File(ctx, path)
	if errors.Is(err, runowner.ErrBusy) {
		return nil, errStartRunning
	}
	if err != nil {
		return nil, fmt.Errorf("recording that start is running: %w", err)
	}
	// The file may be left from an earlier start; its time is this one's.
	now := time.Now()
	_ = os.Chtimes(path, now, now)
	return &startMarker{lock: lock, path: path}, nil
}

// end releases the marker, and removes it when start completed. Best effort:
// a file left behind only changes what `incident status` advises.
func (m *startMarker) end(completed bool) {
	if completed {
		_ = os.Remove(m.path)
	}
	_ = m.lock.Close()
}

// noIncidentMessage says why no incident is active and what to run: the lab is
// still being built, its build did not finish, or nothing was injected.
func noIncidentMessage(ctx context.Context, eng *incident.Engine, stateDir string) string {
	const none = "No incident is active. Inject one with: labctl incident inject --random"
	path := filepath.Join(stateDir, startMarkerFile)
	info, err := os.Stat(path)
	if err != nil {
		return none
	}
	lock, err := runowner.ProbeFile(ctx, path)
	if errors.Is(err, runowner.ErrBusy) {
		return fmt.Sprintf("No incident yet: labctl start is still building your lab (%s so far).\n"+
			"It breaks the app as its last step, then prints your brief in the terminal where it runs.",
			time.Since(info.ModTime()).Round(time.Second))
	}
	if err != nil { // the start ended since the Stat
		return none
	}
	_ = lock.Close()
	// An incident solved after that start means the lab was finished another way.
	if past, err := eng.History(); err == nil && len(past) > 0 && past[len(past)-1].ResolvedAt.After(info.ModTime()) {
		return none
	}
	return "No incident yet: labctl start did not finish, so nothing was broken.\n" +
		"Run it again. It keeps what is already built: labctl start"
}
