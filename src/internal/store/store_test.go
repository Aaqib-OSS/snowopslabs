// SPDX-License-Identifier: Apache-2.0

package store

import (
	"context"
	"database/sql"
	"errors"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

// newStore opens a store in a temp directory. Every test is hermetic: its own
// file, its own directory, removed by the test framework.
func newStore(t *testing.T, opts ...Option) *Store {
	t.Helper()
	s, err := Open(context.Background(), filepath.Join(t.TempDir(), "test.db"), opts...)
	if err != nil {
		t.Fatalf("Open: %v", err)
	}
	t.Cleanup(func() {
		if err := s.Close(); err != nil {
			t.Errorf("Close: %v", err)
		}
	})
	return s
}

func TestOpen(t *testing.T) {
	ctx := context.Background()

	t.Run("creates the file and applies every migration", func(t *testing.T) {
		path := filepath.Join(t.TempDir(), "nested", "dir", "test.db")
		s, err := Open(ctx, path)
		if err != nil {
			t.Fatalf("Open: %v", err)
		}
		defer s.Close()

		if _, err := os.Stat(path); err != nil {
			t.Errorf("database file not created: %v", err)
		}
		version, err := s.SchemaVersion(ctx)
		if err != nil {
			t.Fatalf("SchemaVersion: %v", err)
		}
		if version < 1 {
			t.Errorf("schema version = %d, want >= 1", version)
		}
	})

	t.Run("is idempotent across reopens", func(t *testing.T) {
		path := filepath.Join(t.TempDir(), "test.db")

		first, err := Open(ctx, path)
		if err != nil {
			t.Fatalf("first Open: %v", err)
		}
		v1, _ := first.SchemaVersion(ctx)
		if err := first.CreateRun(ctx, Run{ID: "r1", Kind: "test"}); err != nil {
			t.Fatalf("CreateRun: %v", err)
		}
		first.Close()

		second, err := Open(ctx, path)
		if err != nil {
			t.Fatalf("reopen: %v", err)
		}
		defer second.Close()

		v2, _ := second.SchemaVersion(ctx)
		if v1 != v2 {
			t.Errorf("schema version changed on reopen: %d -> %d", v1, v2)
		}
		// Re-running migrations must not have wiped anything.
		if _, err := second.GetRun(ctx, "r1"); err != nil {
			t.Errorf("data lost across reopen: %v", err)
		}
	})

	t.Run("rejects an empty path", func(t *testing.T) {
		if _, err := Open(ctx, ""); err == nil {
			t.Fatal("expected an error for an empty path")
		}
	})

	t.Run("refuses a schema newer than this build", func(t *testing.T) {
		path := filepath.Join(t.TempDir(), "test.db")
		s, err := Open(ctx, path)
		if err != nil {
			t.Fatalf("Open: %v", err)
		}
		// Pretend a future build migrated this database.
		if _, err := s.DB().ExecContext(ctx,
			`INSERT INTO schema_migrations (version, name, applied_at) VALUES (9999, 'future', 0)`); err != nil {
			t.Fatalf("seeding future migration: %v", err)
		}
		s.Close()

		_, err = Open(ctx, path)
		if !errors.Is(err, ErrSchemaTooNew) {
			t.Fatalf("error = %v, want ErrSchemaTooNew", err)
		}
		// The message must tell the user what to do, not just what went wrong.
		if !strings.Contains(err.Error(), "upgrade labctl") {
			t.Errorf("error should suggest a fix, got: %v", err)
		}
	})

	t.Run("honours a cancelled context", func(t *testing.T) {
		cancelled, cancel := context.WithCancel(ctx)
		cancel()
		if _, err := Open(cancelled, filepath.Join(t.TempDir(), "test.db")); err == nil {
			t.Fatal("expected an error when the context is already cancelled")
		}
	})
}

func TestClose(t *testing.T) {
	t.Run("a nil store closes without panicking", func(t *testing.T) {
		var s *Store
		if err := s.Close(); err != nil {
			t.Errorf("Close on nil: %v", err)
		}
	})

	t.Run("double close is safe", func(t *testing.T) {
		s, err := Open(context.Background(), filepath.Join(t.TempDir(), "test.db"))
		if err != nil {
			t.Fatalf("Open: %v", err)
		}
		if err := s.Close(); err != nil {
			t.Fatalf("first Close: %v", err)
		}
		if err := s.Close(); err != nil {
			t.Errorf("second Close: %v", err)
		}
	})
}

func TestLoadMigrations(t *testing.T) {
	migrations, err := loadMigrations()
	if err != nil {
		t.Fatalf("loadMigrations: %v", err)
	}
	if len(migrations) == 0 {
		t.Fatal("no migrations embedded - the //go:embed directive is broken")
	}
	for i := 1; i < len(migrations); i++ {
		if migrations[i-1].version >= migrations[i].version {
			t.Errorf("migrations out of order: %d before %d",
				migrations[i-1].version, migrations[i].version)
		}
	}
	for _, m := range migrations {
		if strings.TrimSpace(m.sql) == "" {
			t.Errorf("migration %s is empty", m.name)
		}
	}
}

func TestDefaultPath(t *testing.T) {
	t.Run("honours SNOWOPS_HOME", func(t *testing.T) {
		t.Setenv("SNOWOPS_HOME", "/custom/home")
		got, err := DefaultPath()
		if err != nil {
			t.Fatalf("DefaultPath: %v", err)
		}
		if want := filepath.Join("/custom/home", "snowops.db"); got != want {
			t.Errorf("got %q, want %q", got, want)
		}
	})

	t.Run("falls back to the home directory", func(t *testing.T) {
		t.Setenv("SNOWOPS_HOME", "")
		got, err := DefaultPath()
		if err != nil {
			t.Skipf("no home directory in this environment: %v", err)
		}
		if !strings.HasSuffix(got, filepath.Join("", "snowops.db")) {
			t.Errorf("got %q, want a path ending in /snowops.db", got)
		}
	})
}

func TestMicroRoundTrip(t *testing.T) {
	tests := []struct {
		name string
		in   time.Time
	}{
		{"zero time stays zero", time.Time{}},
		{"epoch", time.UnixMicro(0).UTC()},
		{"a normal instant", time.Date(2026, 7, 26, 12, 34, 56, 789000000, time.UTC)},
		{"before the epoch", time.Date(1969, 1, 1, 0, 0, 0, 0, time.UTC)},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			got := fromMicro(micro(tt.in))
			if tt.in.IsZero() {
				if !got.IsZero() {
					t.Errorf("zero time round-tripped to %v", got)
				}
				return
			}
			if !got.Equal(tt.in) {
				t.Errorf("round trip: got %v, want %v", got, tt.in)
			}
		})
	}
}

func TestStatusTerminal(t *testing.T) {
	tests := []struct {
		status   Status
		terminal bool
		valid    bool
	}{
		{StatusQueued, false, true},
		{StatusRunning, false, true},
		{StatusSucceeded, true, true},
		{StatusFailed, true, true},
		{StatusCancelled, true, true},
		{StatusTimedOut, true, true},
		{Status("bogus"), false, false},
		{Status(""), false, false},
	}
	for _, tt := range tests {
		t.Run(string(tt.status), func(t *testing.T) {
			if got := tt.status.Terminal(); got != tt.terminal {
				t.Errorf("Terminal() = %v, want %v", got, tt.terminal)
			}
			if got := tt.status.Valid(); got != tt.valid {
				t.Errorf("Valid() = %v, want %v", got, tt.valid)
			}
		})
	}
}

func TestOpenMigratesPreviousSchemaWithoutDataLoss(t *testing.T) {
	ctx := context.Background()
	path := filepath.Join(t.TempDir(), "previous-schema.db")

	db, err := sql.Open("sqlite", path+"?_pragma=foreign_keys(ON)")
	if err != nil {
		t.Fatalf("open fixture database: %v", err)
	}
	db.SetMaxOpenConns(1)
	t.Cleanup(func() { _ = db.Close() })

	if _, err := db.ExecContext(ctx, `
		CREATE TABLE schema_migrations (
			version INTEGER PRIMARY KEY,
			name TEXT NOT NULL,
			applied_at INTEGER NOT NULL
		)
	`); err != nil {
		t.Fatalf("create migration history: %v", err)
	}

	migrations, err := loadMigrations()
	if err != nil {
		t.Fatalf("load migrations: %v", err)
	}
	if len(migrations) < 2 {
		t.Fatal("at least two migrations are required to test an upgrade")
	}
	latestVersion := migrations[len(migrations)-1].version
	previousVersion := migrations[len(migrations)-2].version
	for _, migration := range migrations {
		if migration.version > previousVersion {
			break
		}
		tx, err := db.BeginTx(ctx, nil)
		if err != nil {
			t.Fatalf("begin migration %s: %v", migration.name, err)
		}
		if _, err := tx.ExecContext(ctx, migration.sql); err != nil {
			_ = tx.Rollback()
			t.Fatalf("apply migration %s: %v", migration.name, err)
		}
		if _, err := tx.ExecContext(ctx,
			`INSERT INTO schema_migrations (version, name, applied_at) VALUES (?, ?, ?)`,
			migration.version, migration.name, int64(migration.version)); err != nil {
			_ = tx.Rollback()
			t.Fatalf("record migration %s: %v", migration.name, err)
		}
		if err := tx.Commit(); err != nil {
			t.Fatalf("commit migration %s: %v", migration.name, err)
		}
	}

	if _, err := db.ExecContext(ctx, `
		INSERT INTO runs (
			id, kind, target, lock_key, status, actor, argv, script, timeout_ms,
			queued_at, started_at, ended_at, duration_us, exit_code, error,
			owner_id, recovery_state, recovery_reason, released_at, released_by
		) VALUES (
			'run-before-upgrade', 'scenario.activate', 'demo', 'demo-lock',
			'succeeded', 'operator', '["activate","demo"]', 'run demo', 30000,
			100, 110, 120, 10, 0, '', 'owner-1', 'none', '', NULL, ''
		)
	`); err != nil {
		t.Fatalf("seed run: %v", err)
	}
	if _, err := db.ExecContext(ctx, `
		INSERT INTO run_logs (run_id, seq, ts, stream, text)
		VALUES ('run-before-upgrade', 1, 115, 'stdout', 'activation complete')
	`); err != nil {
		t.Fatalf("seed run log: %v", err)
	}
	if _, err := db.ExecContext(ctx, `
		INSERT INTO audit (id, ts, actor, action, target, run_id, source, detail)
		VALUES (41, 125, 'operator', 'scenario.activate', 'demo',
			'run-before-upgrade', 'cli', 'completed successfully')
	`); err != nil {
		t.Fatalf("seed audit record: %v", err)
	}
	if _, err := db.ExecContext(ctx, `
		INSERT INTO components (
			id, kind, owner, ref, namespace, status, install_run, remove_run,
			installed_at, removed_at, updated_at
		) VALUES (
			'platform:ingress/traefik', 'platform', '', 'traefik', 'kube-system',
			'installed', 'run-before-upgrade', NULL, 130, NULL, 140
		)
	`); err != nil {
		t.Fatalf("seed component: %v", err)
	}
	if err := db.Close(); err != nil {
		t.Fatalf("close fixture database: %v", err)
	}

	s, err := Open(ctx, path)
	if err != nil {
		t.Fatalf("open and migrate previous schema: %v", err)
	}
	t.Cleanup(func() { _ = s.Close() })
	version, err := s.SchemaVersion(ctx)
	if err != nil {
		t.Fatalf("read migrated schema version: %v", err)
	}
	if version != latestVersion {
		t.Fatalf("schema version = %d, want %d", version, latestVersion)
	}

	var sessionsTableCount int
	if err := s.DB().QueryRowContext(ctx,
		`SELECT COUNT(*) FROM sqlite_master WHERE type = 'table' AND name = 'sessions'`,
	).Scan(&sessionsTableCount); err != nil {
		t.Fatalf("check sessions table: %v", err)
	}
	if sessionsTableCount != 1 {
		t.Fatalf("sessions table count = %d, want 1", sessionsTableCount)
	}

	assertRunDataPreserved := func(db *sql.DB) {
		t.Helper()

		var kind, target, status, actor, argv, script, runError string
		var timeoutMS, queuedAt, startedAt, endedAt, durationUS, exitCode int64
		var ownerID, recoveryState, recoveryReason, releasedBy string
		var releasedAt sql.NullInt64
		err := db.QueryRowContext(ctx, `
			SELECT kind, target, status, actor, argv, script, timeout_ms,
				queued_at, started_at, ended_at, duration_us, exit_code, error,
				owner_id, recovery_state, recovery_reason, released_at, released_by
			FROM runs WHERE id = 'run-before-upgrade'
		`).Scan(
			&kind, &target, &status, &actor, &argv, &script, &timeoutMS,
			&queuedAt, &startedAt, &endedAt, &durationUS, &exitCode, &runError,
			&ownerID, &recoveryState, &recoveryReason, &releasedAt, &releasedBy,
		)
		if err != nil {
			t.Fatalf("read preserved run: %v", err)
		}
		if kind != "scenario.activate" || target != "demo" || status != "succeeded" ||
			actor != "operator" || argv != `["activate","demo"]` || script != "run demo" ||
			timeoutMS != 30000 || queuedAt != 100 || startedAt != 110 || endedAt != 120 ||
			durationUS != 10 || exitCode != 0 || runError != "" || ownerID != "owner-1" ||
			recoveryState != "none" || recoveryReason != "" || releasedAt.Valid || releasedBy != "" {
			t.Fatalf("run data changed during migration: kind=%q target=%q status=%q actor=%q argv=%q script=%q timeout=%d queued=%d started=%d ended=%d duration=%d exit=%d error=%q owner=%q recovery=%q reason=%q releasedAt=%v releasedBy=%q",
				kind, target, status, actor, argv, script, timeoutMS, queuedAt, startedAt,
				endedAt, durationUS, exitCode, runError, ownerID, recoveryState,
				recoveryReason, releasedAt, releasedBy)
		}

		var logSeq, logTS int64
		var logStream, logText string
		if err := db.QueryRowContext(ctx, `
			SELECT seq, ts, stream, text FROM run_logs
			WHERE run_id = 'run-before-upgrade'
		`).Scan(&logSeq, &logTS, &logStream, &logText); err != nil {
			t.Fatalf("read preserved run log: %v", err)
		}
		if logSeq != 1 || logTS != 115 || logStream != "stdout" || logText != "activation complete" {
			t.Fatalf("run log changed during migration: seq=%d ts=%d stream=%q text=%q",
				logSeq, logTS, logStream, logText)
		}

		var auditID, auditTS int64
		var auditActor, auditAction, auditTarget, auditRunID, auditSource, auditDetail string
		if err := db.QueryRowContext(ctx, `
			SELECT id, ts, actor, action, target, run_id, source, detail
			FROM audit WHERE id = 41
		`).Scan(&auditID, &auditTS, &auditActor, &auditAction, &auditTarget,
			&auditRunID, &auditSource, &auditDetail); err != nil {
			t.Fatalf("read preserved audit record: %v", err)
		}
		if auditID != 41 || auditTS != 125 || auditActor != "operator" ||
			auditAction != "scenario.activate" || auditTarget != "demo" ||
			auditRunID != "run-before-upgrade" || auditSource != "cli" ||
			auditDetail != "completed successfully" {
			t.Fatalf("audit record changed during migration: id=%d ts=%d actor=%q action=%q target=%q run=%q source=%q detail=%q",
				auditID, auditTS, auditActor, auditAction, auditTarget,
				auditRunID, auditSource, auditDetail)
		}

		var componentID, componentKind, componentOwner, componentRef string
		var componentNamespace, componentStatus, installRun string
		var installedAt, updatedAt int64
		var removeRun sql.NullString
		var removedAt sql.NullInt64
		if err := db.QueryRowContext(ctx, `
			SELECT id, kind, owner, ref, namespace, status, install_run, remove_run,
				installed_at, removed_at, updated_at
			FROM components WHERE id = 'platform:ingress/traefik'
		`).Scan(&componentID, &componentKind, &componentOwner, &componentRef,
			&componentNamespace, &componentStatus, &installRun, &removeRun,
			&installedAt, &removedAt, &updatedAt); err != nil {
			t.Fatalf("read preserved component: %v", err)
		}
		if componentID != "platform:ingress/traefik" || componentKind != "platform" ||
			componentOwner != "" || componentRef != "traefik" ||
			componentNamespace != "kube-system" || componentStatus != "installed" ||
			installRun != "run-before-upgrade" || removeRun.Valid ||
			installedAt != 130 || removedAt.Valid || updatedAt != 140 {
			t.Fatalf("component changed during migration: id=%q kind=%q owner=%q ref=%q namespace=%q status=%q installRun=%q removeRun=%v installedAt=%d removedAt=%v updatedAt=%d",
				componentID, componentKind, componentOwner, componentRef,
				componentNamespace, componentStatus, installRun, removeRun,
				installedAt, removedAt, updatedAt)
		}
	}

	assertRunDataPreserved(s.DB())
	if err := s.Close(); err != nil {
		t.Fatalf("close upgraded store: %v", err)
	}

	reopened, err := Open(ctx, path)
	if err != nil {
		t.Fatalf("reopen upgraded store: %v", err)
	}
	defer reopened.Close()

	reopenedVersion, err := reopened.SchemaVersion(ctx)
	if err != nil {
		t.Fatalf("read schema version after reopen: %v", err)
	}
	if reopenedVersion != latestVersion {
		t.Fatalf("schema version after reopen = %d, want %d", reopenedVersion, latestVersion)
	}
	assertRunDataPreserved(reopened.DB())
}
