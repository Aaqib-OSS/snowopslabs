// SPDX-License-Identifier: Apache-2.0

package auth

import (
	"io/fs"
	"log/slog"
	"os"
	"sync"
	"time"
)

// UsersWatch keeps a running server's users in step with the users file, so
// `labctl users add` and `labctl users remove` apply without a restart. It
// checks the file at most once per interval and loads it again when it was
// replaced, created or deleted, or its size or modification time changed. A
// file that fails to load keeps the last good users, so a half-written edit
// cannot lock everyone out.
type UsersWatch struct {
	path  string
	every time.Duration
	now   func() time.Time // injectable for tests

	mu      sync.Mutex
	users   *Store
	seen    fs.FileInfo // the file at the last check; nil when it was missing
	checked time.Time
}

// WatchUsers loads the users file at path and returns a watch that checks it
// again at most once every interval. When the first load fails, the error is
// returned with a watch that has no users: nobody can log in until the file
// is fixed, and the fixed file is then picked up like any other edit.
func WatchUsers(path string, every time.Duration) (*UsersWatch, error) {
	w := &UsersWatch{path: path, every: every, now: time.Now, users: NewStore()}
	w.checked = w.now()
	w.seen = statUsers(path)
	users, err := LoadStore(path)
	if err != nil {
		return w, err
	}
	w.users = users
	return w, nil
}

// Users returns the current users, loading the file again first when the
// interval has passed and the file changed.
func (w *UsersWatch) Users() *Store {
	w.mu.Lock()
	defer w.mu.Unlock()
	now := w.now()
	if now.Sub(w.checked) < w.every {
		return w.users
	}
	w.checked = now
	cur := statUsers(w.path)
	if sameUsersFile(w.seen, cur) {
		return w.users
	}
	w.seen = cur
	users, err := LoadStore(w.path)
	if err != nil {
		slog.Warn("users file changed but failed to load; keeping the previous users",
			"error", err, "path", w.path)
		return w.users
	}
	slog.Info("users file reloaded", "users", users.Count(), "path", w.path)
	w.users = users
	return w.users
}

// statUsers returns the users file's info, or nil when it cannot be read.
func statUsers(path string) fs.FileInfo {
	fi, err := os.Stat(path)
	if err != nil {
		return nil
	}
	return fi
}

// sameUsersFile reports whether two checks saw the same users file: both
// missing, or the same file with the same size and modification time.
// `labctl users` replaces the file by a rename, and a mounted Secret moves to
// a new file on update, so either shows up as a different file.
func sameUsersFile(a, b fs.FileInfo) bool {
	if a == nil || b == nil {
		return a == nil && b == nil
	}
	return os.SameFile(a, b) && a.Size() == b.Size() && a.ModTime().Equal(b.ModTime())
}
