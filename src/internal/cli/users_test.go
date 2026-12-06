// SPDX-License-Identifier: Apache-2.0

package cli

import (
	"context"
	"errors"
	"io"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/snowops-oss/snowopslabs/internal/store"
)

func TestUsers_RemoveEndsOnlyThatUsersSessions(t *testing.T) {
	l := newTerminal(t)
	l.mustRun("users", "add", "olive", "--role", "operator", "--password", "pw")
	l.mustRun("users", "add", "pat", "--role", "participant", "--password", "pw")
	dbPath := filepath.Join(l.Home, "snowops.db")
	open := func() *store.Store {
		t.Helper()
		st, err := store.Open(t.Context(), dbPath)
		if err != nil {
			t.Fatal(err)
		}
		return st
	}
	st := open()
	now := time.Now()
	for hash, user := range map[string]string{"o1": "olive", "o2": "olive", "p1": "pat"} {
		if err := st.InsertSession(t.Context(), store.Session{TokenHash: hash, User: user, Role: "operator", CreatedAt: now, ExpiresAt: now.Add(time.Hour)}); err != nil {
			t.Fatal(err)
		}
	}
	if err := st.Close(); err != nil {
		t.Fatal(err)
	}

	r := l.mustRun("users", "remove", "olive")
	if !strings.Contains(r.stdout, `User "olive" removed`) || !strings.Contains(r.stdout, `Ended 2 login sessions of "olive"`) {
		t.Errorf("remove does not say it ended olive's sessions:\n%s", r.stdout)
	}
	st = open()
	defer func() { _ = st.Close() }()
	for _, hash := range []string{"o1", "o2"} {
		if _, err := st.Session(t.Context(), hash); !errors.Is(err, store.ErrSessionNotFound) {
			t.Errorf("olive's session %s outlived the removal: %v", hash, err)
		}
	}
	if _, err := st.Session(t.Context(), "p1"); err != nil {
		t.Errorf("removing olive ended pat's session: %v", err)
	}
}

func TestUsers_RemoveWhenTheLabDatabaseWillNotOpen(t *testing.T) {
	l := newTerminal(t)
	l.mustRun("users", "add", "olive", "--role", "operator", "--password", "pw")
	original := openStore
	openStore = func(context.Context) (*store.Store, error) { return nil, io.ErrUnexpectedEOF }
	t.Cleanup(func() { openStore = original })

	r := l.mustRun("users", "remove", "olive")
	if !strings.Contains(r.stderr, `Warning: the login sessions of "olive" were not ended: unexpected EOF`) {
		t.Errorf("remove does not say the sessions were left:\nstderr:\n%s", r.stderr)
	}
	if list := l.mustRun("users", "list"); !strings.Contains(list.stdout, "No users defined") {
		t.Errorf("the user was not removed:\n%s", list.stdout)
	}
}

func TestUsers_Journey(t *testing.T) {
	l := newTerminal(t)
	var steps []cliResult
	step := func(args ...string) cliResult {
		t.Helper()
		r := l.mustRun(args...)
		steps = append(steps, r)
		return r
	}

	step("users", "list")
	step("users", "add", "olive", "--role", "operator", "--password", "s3cret-pass")
	l.stdin = "typed-pass\n"
	step("users", "add", "pat", "--role", "participant")
	if r := step("users", "list"); !strings.Contains(r.stdout, "olive   operator") || !strings.Contains(r.stdout, "pat     participant") {
		t.Errorf("list does not show both users with their roles:\n%s", r.stdout)
	}
	if r := step("users", "add", "pat", "--role", "operator", "--password", "another-pass"); !strings.Contains(r.stdout, `User "pat" updated (role: operator)`) {
		t.Errorf("adding an existing user does not report an update:\n%s", r.stdout)
	}
	step("users", "remove", "olive")
	step("users", "list")
	l.golden("users_journey", steps...)

	// The file holds hashes; no password a user typed is ever written.
	data, err := os.ReadFile(filepath.Join(l.Home, "state", "clitest", "users.yaml"))
	if err != nil {
		t.Fatal(err)
	}
	for _, secret := range []string{"s3cret-pass", "typed-pass", "another-pass"} {
		if strings.Contains(string(data), secret) {
			t.Errorf("the users file stores the password %q in plain text", secret)
		}
	}
	for _, r := range steps {
		if strings.Contains(r.stdout+r.stderr, "pbkdf2") || strings.Contains(r.stdout, "s3cret-pass") {
			t.Errorf("`labctl %s` prints a password or its hash:\n%s", strings.Join(r.args, " "), r.stdout)
		}
	}
}

func TestUsers_PasswordFromTheEnvironment(t *testing.T) {
	l := newTerminal(t)
	t.Setenv("LABCTL_PASSWORD", "from-the-env")
	if r := l.mustRun("users", "add", "olive", "--role", "operator"); strings.Contains(r.stdout, "Password:") {
		t.Errorf("the password was prompted for although LABCTL_PASSWORD was set:\n%s", r.stdout)
	}
}

func TestUsers_Failures(t *testing.T) {
	tests := []struct {
		name    string
		stdin   string
		args    []string
		wantErr string
	}{
		{"a role that does not exist", "", []string{"users", "add", "olive", "--role", "admin", "--password", "x"}, `invalid role "admin" (want operator or participant)`},
		{"no password anywhere", "", []string{"users", "add", "olive", "--role", "operator"}, "no password provided"},
		{"an empty password typed", "\n", []string{"users", "add", "olive", "--role", "operator"}, "password must not be empty"},
		{"remove a user that does not exist", "", []string{"users", "remove", "ghost"}, `user "ghost" not found`},
		{"list takes no arguments", "", []string{"users", "list", "extra"}, "unknown command"},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			l := newTerminal(t)
			l.stdin = tt.stdin
			r := l.run(tt.args...)
			if r.exitCode() != 1 || !strings.Contains(r.stderr, tt.wantErr) {
				t.Errorf("exit %d, stderr %q; want exit 1 saying %q", r.exitCode(), r.stderr, tt.wantErr)
			}
			if list := l.mustRun("users", "list"); !strings.Contains(list.stdout, "No users defined") {
				t.Errorf("a refused command changed the users file:\n%s", list.stdout)
			}
		})
	}
}
