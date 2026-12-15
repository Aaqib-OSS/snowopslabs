package main

import (
	"context"
	"fmt"
	"strconv"
	"time"

	"github.com/jackc/pgx/v5/pgxpool"
	"github.com/prometheus/client_golang/prometheus"
)

// dbRetryPeriod is how often the pool tops itself back up to its size when the
// server refused connections.
var dbRetryPeriod = 5 * time.Second

const (
	// defaultPoolSize is the connections one replica holds when DB_POOL_SIZE is unset.
	defaultPoolSize = 5
	// dbQueryTimeout bounds the query "/" runs, well under the server's write
	// timeout, so the client gets the app's 500 and the driver's error.
	dbQueryTimeout = 3 * time.Second
	// dbConnectTimeout bounds one attempt to open a connection.
	dbConnectTimeout = 5 * time.Second
)

// database is the Postgres access "/" needs. The interface keeps the handler
// testable without a server.
type database interface {
	// ping runs SELECT 1 through the pool.
	ping(ctx context.Context) error
	stats() poolStats
	close()
}

// poolStats is a snapshot of the pool's connections.
type poolStats struct {
	acquired, idle, total, max int32
}

// parsePoolSize reads DB_POOL_SIZE: a whole number of connections, 1 or more.
// An empty value is the default.
func parsePoolSize(raw string) (int32, error) {
	if raw == "" {
		return defaultPoolSize, nil
	}
	n, err := strconv.ParseInt(raw, 10, 32)
	if err != nil || n < 1 {
		return 0, fmt.Errorf("DB_POOL_SIZE=%q is not a connection count: set it to a whole number of 1 or more, such as %d", raw, defaultPoolSize)
	}
	return int32(n), nil
}

// configureDatabase returns the database named by DATABASE_URL, or nil when it
// is empty, which leaves the app without one.
func configureDatabase(ctx context.Context, url, rawPoolSize string) (database, error) {
	if url == "" {
		return nil, nil
	}
	size, err := parsePoolSize(rawPoolSize)
	if err != nil {
		return nil, err
	}
	d, err := openDatabase(ctx, url, size)
	if err != nil {
		return nil, err
	}
	return d, nil
}

// pgDB is a pgx connection pool.
type pgDB struct {
	pool *pgxpool.Pool
}

// openDatabase builds a pool of exactly size connections, as production pools
// are often configured: it opens all of them and keeps them. It returns
// without waiting for Postgres, which pgxpool connects to in the background
// and again every dbRetryPeriod, so a refused connection does not stop the app
// from serving.
func openDatabase(ctx context.Context, url string, size int32) (*pgDB, error) {
	cfg, err := pgxpool.ParseConfig(url)
	if err != nil {
		return nil, fmt.Errorf("DATABASE_URL is not a Postgres connection URL: %w", err)
	}
	cfg.MaxConns = size
	cfg.MinConns = size
	cfg.HealthCheckPeriod = dbRetryPeriod
	cfg.ConnConfig.ConnectTimeout = dbConnectTimeout
	pool, err := pgxpool.NewWithConfig(ctx, cfg)
	if err != nil {
		return nil, fmt.Errorf("creating the database pool: %w", err)
	}
	return &pgDB{pool: pool}, nil
}

func (d *pgDB) ping(ctx context.Context) error {
	ctx, cancel := context.WithTimeout(ctx, dbQueryTimeout)
	defer cancel()
	var one int
	if err := d.pool.QueryRow(ctx, "SELECT 1").Scan(&one); err != nil {
		return err
	}
	return nil
}

func (d *pgDB) stats() poolStats {
	s := d.pool.Stat()
	return poolStats{acquired: s.AcquiredConns(), idle: s.IdleConns(), total: s.TotalConns(), max: s.MaxConns()}
}

func (d *pgDB) close() { d.pool.Close() }

// poolCollector exposes the pool's connections to Prometheus at scrape time,
// in the OpenTelemetry database client metric names.
type poolCollector struct {
	db        database
	count     *prometheus.Desc
	maxConnsD *prometheus.Desc
}

func newPoolCollector(db database) *poolCollector {
	labels := prometheus.Labels{"app": serviceName}
	return &poolCollector{
		db: db,
		count: prometheus.NewDesc("db_client_connection_count",
			"Connections in the database pool, by state.", []string{"state"}, labels),
		maxConnsD: prometheus.NewDesc("db_client_connection_max",
			"Connections the database pool is sized to hold.", nil, labels),
	}
}

func (c *poolCollector) Describe(ch chan<- *prometheus.Desc) {
	ch <- c.count
	ch <- c.maxConnsD
}

func (c *poolCollector) Collect(ch chan<- prometheus.Metric) {
	s := c.db.stats()
	ch <- prometheus.MustNewConstMetric(c.count, prometheus.GaugeValue, float64(s.acquired), "used")
	ch <- prometheus.MustNewConstMetric(c.count, prometheus.GaugeValue, float64(s.idle), "idle")
	ch <- prometheus.MustNewConstMetric(c.maxConnsD, prometheus.GaugeValue, float64(s.max))
}
