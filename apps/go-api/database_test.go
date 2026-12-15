package main

import (
	"context"
	"errors"
	"net"
	"net/http"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/jackc/pgx/v5/pgproto3"
	"github.com/prometheus/client_golang/prometheus"
	"github.com/prometheus/client_golang/prometheus/testutil"
)

// fakeDB answers ping with err and reports stat.
type fakeDB struct {
	err  error
	stat poolStats
}

func (f *fakeDB) ping(context.Context) error { return f.err }
func (f *fakeDB) stats() poolStats           { return f.stat }
func (f *fakeDB) close()                     {}

// withDatabase sets the package's database for one test.
func withDatabase(t *testing.T, d database) {
	t.Helper()
	prev := db
	db = d
	t.Cleanup(func() { db = prev })
}

const tooManyClients = `failed to connect to ` + "`user=app database=app`" +
	`: server error (FATAL: sorry, too many clients already (SQLSTATE 53300))`

func TestParsePoolSize(t *testing.T) {
	tests := []struct {
		name    string
		raw     string
		want    int32
		wantErr string
	}{
		{"unset is the default", "", 5, ""},
		{"a number is used", "12", 12, ""},
		{"one is the smallest pool", "1", 1, ""},
		{"zero is refused", "0", 0, "set it to a whole number of 1 or more"},
		{"a negative number is refused", "-3", 0, "set it to a whole number of 1 or more"},
		{"words are refused", "many", 0, "DB_POOL_SIZE=\"many\""},
		{"a fraction is refused", "2.5", 0, "set it to a whole number of 1 or more"},
		{"a number too big for a pool is refused", "99999999999", 0, "set it to a whole number of 1 or more"},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			got, err := parsePoolSize(tt.raw)
			if tt.wantErr != "" {
				if err == nil || !strings.Contains(err.Error(), tt.wantErr) {
					t.Fatalf("parsePoolSize(%q) error = %v, want it to contain %q", tt.raw, err, tt.wantErr)
				}
				return
			}
			if err != nil || got != tt.want {
				t.Fatalf("parsePoolSize(%q) = %d, %v, want %d", tt.raw, got, err, tt.want)
			}
		})
	}
}

func TestConfigureDatabase(t *testing.T) {
	tests := []struct {
		name     string
		url      string
		size     string
		wantNil  bool
		wantErr  string
		wantSize int32
	}{
		{"no URL means no database", "", "garbage", true, "", 0},
		{"a bad pool size is refused", "postgres://app@127.0.0.1:1/app", "x", true, "DB_POOL_SIZE", 0},
		{"a bad URL is refused", "://not a url", "", true, "DATABASE_URL is not a Postgres connection URL", 0},
		{"the pool is sized as asked", "postgres://app@127.0.0.1:1/app?sslmode=disable", "7", false, "", 7},
		{"the pool defaults to five", "postgres://app@127.0.0.1:1/app?sslmode=disable", "", false, "", 5},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			got, err := configureDatabase(t.Context(), tt.url, tt.size)
			if tt.wantErr != "" {
				if err == nil || !strings.Contains(err.Error(), tt.wantErr) {
					t.Fatalf("error = %v, want it to contain %q", err, tt.wantErr)
				}
				if got != nil {
					t.Fatalf("returned a database with the error %v", err)
				}
				return
			}
			if err != nil {
				t.Fatal(err)
			}
			if tt.wantNil {
				if got != nil {
					t.Fatalf("got a database for URL %q", tt.url)
				}
				return
			}
			t.Cleanup(got.close)
			if got := got.stats().max; got != tt.wantSize {
				t.Errorf("pool max = %d, want %d", got, tt.wantSize)
			}
		})
	}
}

func TestRoot_QueriesTheDatabaseWhenOneIsSet(t *testing.T) {
	tests := []struct {
		name       string
		db         database
		wantStatus int
		wantKey    string
		wantValue  string
	}{
		{"no database: the body is unchanged", nil, http.StatusOK, "", ""},
		{"a healthy database is reported", &fakeDB{}, http.StatusOK, "database", "ok"},
		{"a refused connection fails the request with Postgres' own words", &fakeDB{err: errors.New(tooManyClients)},
			http.StatusInternalServerError, "error", "FATAL: sorry, too many clients already (SQLSTATE 53300)"},
		{"a query that times out fails the request", &fakeDB{err: context.DeadlineExceeded},
			http.StatusInternalServerError, "error", "context deadline exceeded"},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			logs := handlerEnv(t, "")
			withDatabase(t, tt.db)
			code, body := serve(t, handleRoot, "/")
			if code != tt.wantStatus {
				t.Fatalf("status = %d, want %d: %v", code, tt.wantStatus, body)
			}
			if tt.wantKey == "" {
				if _, ok := body["database"]; ok {
					t.Errorf("body names a database although none is set: %v", body)
				}
				return
			}
			got, _ := body[tt.wantKey].(string)
			if !strings.Contains(got, tt.wantValue) {
				t.Errorf("%s = %q, want it to contain %q", tt.wantKey, got, tt.wantValue)
			}
			if tt.wantStatus == http.StatusInternalServerError {
				if !strings.Contains(logs.String(), "database query failed") || !strings.Contains(logs.String(), tt.wantValue) {
					t.Errorf("the driver's error was not logged: %s", logs.String())
				}
			}
		})
	}
}

func TestProbes_DoNotDependOnTheDatabase(t *testing.T) {
	tests := []struct {
		name    string
		handler http.HandlerFunc
		path    string
	}{
		{"/ready", handleReady, "/ready"},
		{"/health", handleHealth, "/health"},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			handlerEnv(t, "")
			withDatabase(t, &fakeDB{err: errors.New(tooManyClients)})
			code, body := serve(t, tt.handler, tt.path)
			if code != http.StatusOK {
				t.Fatalf("%s = %d with the database down, want 200: one outage must not empty the Service: %v", tt.path, code, body)
			}
		})
	}
	t.Run("/ready reports that a database is configured", func(t *testing.T) {
		handlerEnv(t, "")
		withDatabase(t, &fakeDB{err: errors.New(tooManyClients)})
		_, body := serve(t, handleReady, "/ready")
		if body["database"] != "configured" {
			t.Errorf("database = %v, want configured", body["database"])
		}
	})
	t.Run("/ready names no database when none is set", func(t *testing.T) {
		handlerEnv(t, "")
		withDatabase(t, nil)
		_, body := serve(t, handleReady, "/ready")
		if _, ok := body["database"]; ok {
			t.Errorf("body names a database although none is set: %v", body)
		}
	})
}

func TestDatabaseQueryTimeout_AnswersBeforeTheServerGivesUp(t *testing.T) {
	if dbQueryTimeout >= writeTimeout {
		t.Errorf("dbQueryTimeout %v must be under the server's write timeout %v", dbQueryTimeout, writeTimeout)
	}
}

// refusingPostgres listens like a Postgres at max_connections: it answers every
// startup with the FATAL error the real server sends, and counts the attempts.
func refusingPostgres(t *testing.T) (addr string, attempts func() int) {
	t.Helper()
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	var mu sync.Mutex
	n := 0
	go func() {
		for {
			conn, err := ln.Accept()
			if err != nil {
				return
			}
			go func() {
				defer conn.Close()
				backend := pgproto3.NewBackend(conn, conn)
				if _, err := backend.ReceiveStartupMessage(); err != nil {
					return
				}
				mu.Lock()
				n++
				mu.Unlock()
				backend.Send(&pgproto3.ErrorResponse{
					Severity: "FATAL", SeverityUnlocalized: "FATAL", Code: "53300",
					Message: "sorry, too many clients already",
				})
				_ = backend.Flush()
			}()
		}
	}()
	t.Cleanup(func() { _ = ln.Close() })
	return ln.Addr().String(), func() int {
		mu.Lock()
		defer mu.Unlock()
		return n
	}
}

// A refusing server must not stop the app starting, and the pool must keep
// asking for its connections and report the server's own error.
func TestOpenDatabase_ServesWhilePostgresRefusesAndRetries(t *testing.T) {
	addr, attempts := refusingPostgres(t)
	prev := dbRetryPeriod
	t.Cleanup(func() { dbRetryPeriod = prev })
	dbRetryPeriod = 50 * time.Millisecond

	d, err := openDatabase(t.Context(), "postgres://app:secret@"+addr+"/app?sslmode=disable", 3)
	if err != nil {
		t.Fatalf("openDatabase failed although Postgres is only refusing connections: %v", err)
	}
	t.Cleanup(d.close)

	err = d.ping(t.Context())
	if err == nil {
		t.Fatal("ping succeeded against a server that refuses every connection")
	}
	for _, want := range []string{"FATAL: sorry, too many clients already", "SQLSTATE 53300"} {
		if !strings.Contains(err.Error(), want) {
			t.Errorf("error = %q, want it to contain %q", err, want)
		}
	}
	if strings.Contains(err.Error(), "secret") {
		t.Errorf("error leaks the password: %q", err)
	}

	before := attempts()
	deadline := time.Now().Add(3 * time.Second)
	for attempts() <= before+2 && time.Now().Before(deadline) {
		time.Sleep(20 * time.Millisecond)
	}
	if attempts() <= before+2 {
		t.Errorf("the pool stopped retrying: %d attempts, then %d", before, attempts())
	}
	if s := d.stats(); s.total != 0 || s.max != 3 {
		t.Errorf("stats = %+v, want 0 connections of 3", s)
	}
}

func TestPoolCollector_ExposesTheConnections(t *testing.T) {
	d := &fakeDB{stat: poolStats{acquired: 2, idle: 3, total: 5, max: 5}}
	reg := prometheus.NewPedanticRegistry()
	reg.MustRegister(newPoolCollector(d))
	want := `
# HELP db_client_connection_count Connections in the database pool, by state.
# TYPE db_client_connection_count gauge
db_client_connection_count{app="` + serviceName + `",state="idle"} 3
db_client_connection_count{app="` + serviceName + `",state="used"} 2
# HELP db_client_connection_max Connections the database pool is sized to hold.
# TYPE db_client_connection_max gauge
db_client_connection_max{app="` + serviceName + `"} 5
`
	if err := testutil.GatherAndCompare(reg, strings.NewReader(want)); err != nil {
		t.Error(err)
	}
}
