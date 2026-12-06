// SPDX-License-Identifier: Apache-2.0

package auth

import (
	"os"
	"path/filepath"
	"testing"
	"time"
)

// clock is a test clock for a UsersWatch.
type clock struct{ t time.Time }

func (c *clock) now() time.Time { return c.t }

func (c *clock) advance(d time.Duration) { c.t = c.t.Add(d) }

// usersOf reports whether the watch currently has the named user.
func usersOf(w *UsersWatch, name string) bool {
	_, ok := w.Users().Lookup(name)
	return ok
}

// saveUsers writes the users file the way `labctl users` does.
func saveUsers(t *testing.T, path string, users ...User) {
	t.Helper()
	if err := SaveUsersFile(path, &UsersFile{Users: users}); err != nil {
		t.Fatal(err)
	}
}

func watchWithClock(t *testing.T, path string) (*UsersWatch, *clock) {
	t.Helper()
	c := &clock{t: time.Date(2026, 12, 6, 10, 0, 0, 0, time.UTC)}
	w, err := WatchUsers(path, time.Second)
	if err != nil {
		t.Fatalf("WatchUsers: %v", err)
	}
	w.now = c.now
	w.checked = c.now()
	return w, c
}

func TestUsersWatch_PicksUpAnEditedFile(t *testing.T) {
	path := filepath.Join(t.TempDir(), "users.yaml")
	alice := User{Name: "alice", PasswordHash: "x", Role: RoleOperator}
	bob := User{Name: "bob", PasswordHash: "x", Role: RoleParticipant}
	saveUsers(t, path, alice, bob)
	w, c := watchWithClock(t, path)

	saveUsers(t, path, alice)
	if !usersOf(w, "bob") {
		t.Fatal("the file was checked again before the interval passed")
	}
	c.advance(time.Second)
	if usersOf(w, "bob") {
		t.Error("a removed user is still there after the interval")
	}

	bob.Role = RoleOperator
	saveUsers(t, path, alice, bob)
	c.advance(time.Second)
	if u, ok := w.Users().Lookup("bob"); !ok || u.Role != RoleOperator {
		t.Errorf("Lookup(bob) = %+v, %v; want the operator added back", u, ok)
	}
}

func TestUsersWatch_ABrokenFileKeepsThePreviousUsers(t *testing.T) {
	path := filepath.Join(t.TempDir(), "users.yaml")
	alice := User{Name: "alice", PasswordHash: "x", Role: RoleOperator}
	saveUsers(t, path, alice)
	w, c := watchWithClock(t, path)

	if err := os.WriteFile(path, []byte("users: [\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	c.advance(time.Second)
	if !usersOf(w, "alice") {
		t.Fatal("a file that does not parse dropped the users it had")
	}

	saveUsers(t, path, User{Name: "carol", PasswordHash: "x", Role: RoleParticipant})
	c.advance(time.Second)
	if usersOf(w, "alice") || !usersOf(w, "carol") {
		t.Error("the fixed file was not loaded")
	}
}

func TestUsersWatch_TheFileAppearsOrGoes(t *testing.T) {
	path := filepath.Join(t.TempDir(), "users.yaml")
	w, c := watchWithClock(t, path)
	if w.Users().Count() != 0 {
		t.Fatal("a missing file gave users")
	}

	saveUsers(t, path, User{Name: "alice", PasswordHash: "x", Role: RoleOperator})
	c.advance(time.Second)
	if !usersOf(w, "alice") {
		t.Fatal("a file created after the start was not loaded")
	}

	if err := os.Remove(path); err != nil {
		t.Fatal(err)
	}
	c.advance(time.Second)
	if w.Users().Count() != 0 {
		t.Error("a deleted file left its users in place")
	}
}

func TestWatchUsers_AFileThatFailsAtStart(t *testing.T) {
	path := filepath.Join(t.TempDir(), "users.yaml")
	if err := os.WriteFile(path, []byte("users:\n  - name: alice\n    role: admin\n    passwordHash: x\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	w, err := WatchUsers(path, 0)
	if err == nil {
		t.Fatal("WatchUsers accepted a user with an invalid role")
	}
	if w == nil || w.Users().Count() != 0 {
		t.Fatal("a file that failed to load gave users")
	}

	saveUsers(t, path, User{Name: "alice", PasswordHash: "x", Role: RoleOperator})
	if !usersOf(w, "alice") {
		t.Error("the fixed file was not loaded")
	}
}
