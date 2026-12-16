package main

import (
	"context"
	"encoding/json"
	"flag"
	"fmt"
	"io"
	"log/slog"
	"net"
	"net/http"
	"os"
	"os/signal"
	"strconv"
	"sync"
	"sync/atomic"
	"syscall"
	"time"

	"github.com/prometheus/client_golang/prometheus"
	"github.com/prometheus/client_golang/prometheus/promhttp"
	"go.opentelemetry.io/contrib/instrumentation/net/http/otelhttp"
	"go.opentelemetry.io/otel"
	"go.opentelemetry.io/otel/attribute"
	"go.opentelemetry.io/otel/exporters/otlp/otlptrace/otlptracehttp"
	"go.opentelemetry.io/otel/propagation"
	"go.opentelemetry.io/otel/sdk/resource"
	sdktrace "go.opentelemetry.io/otel/sdk/trace"
	semconv "go.opentelemetry.io/otel/semconv/v1.24.0"
	"go.opentelemetry.io/otel/trace"
)

// build-time version info injected via -ldflags
var (
	version   = "dev"
	commit    = "unknown"
	buildDate = "unknown"
)

var releaseNote = "New release"

// writeTimeout is how long the server lets a handler take to answer.
const writeTimeout = 10 * time.Second

var (
	port            = getEnv("PORT", "8080")
	shutdownTimeout = getDurationEnv("SHUTDOWN_TIMEOUT", 30*time.Second)
	// OTEL_SERVICE_NAME is the OpenTelemetry-standard name; SERVICE_NAME is the
	// pre-existing knob. Honour both so the same value labels metrics, logs and
	// traces - otherwise the three signals cannot be correlated in Grafana.
	serviceName  = getEnv("OTEL_SERVICE_NAME", getEnv("SERVICE_NAME", "go-api"))
	otelEndpoint = getEnv("OTEL_EXPORTER_OTLP_ENDPOINT", "")

	// Behaviour switches for faults and scenarios, all off by default.
	// UPSTREAM_URL is a dependency "/" and "/ready" call on every request.
	upstreamURL = getEnv("UPSTREAM_URL", "")
	// STARTUP_DELAY_SECONDS holds the listener back, as a slow start would.
	startupDelay = time.Duration(getIntEnv("STARTUP_DELAY_SECONDS", 0)) * time.Second
	// CPU_WORK_MS is the CPU work "/" does per request, in milliseconds of an
	// unthrottled core.
	cpuWorkMS = getIntEnv("CPU_WORK_MS", 0)
	// RESPONSE_CACHE_MB caps the memory "/" spends keeping recent responses,
	// so the app's memory climbs with the traffic it serves until the cap.
	responses = newResponseCache(getIntEnv("RESPONSE_CACHE_MB", 0))

	// DATABASE_URL is a Postgres the app queries on "/". DB_POOL_SIZE is the
	// connections each replica opens to it and keeps.
	databaseURL = getEnv("DATABASE_URL", "")
	db          database

	upstreamClient = &http.Client{}
	// upstreamTimeout bounds the call "/" makes. It stays under the server's
	// write timeout, so the client gets the app's 502 and its error rather
	// than a cut connection.
	upstreamTimeout = 8 * time.Second
	// readyUpstreamTimeout bounds the call "/ready" makes, under any probe's
	// timeoutSeconds, so a hanging dependency cannot fail the readiness probe.
	readyUpstreamTimeout = time.Second
	// workPerMS is how many work rounds take one millisecond on this machine.
	workPerMS atomic.Int64
	workSink  atomic.Uint64

	simulateFailure atomic.Bool
	logger          *slog.Logger
	tracer          trace.Tracer

	// OpenTelemetry semantic conventions: http.server.request.duration, with
	// attribute names in their Prometheus form. Semconv defines no separate
	// request counter - the histogram's _count series is the request count - so
	// carrying the status code here is what lets an error rate be derived from
	// it. "app" is not semconv; it is the lab's own selector, matching the pod
	// label every scenario and dashboard filters on.
	//
	// The buckets are the semconv set with 0.1ms, 0.25ms, 0.5ms, 1ms and 2.5ms
	// ahead of it. A request here takes well under a millisecond, so with 5ms
	// as the first bucket every request lands in it and no quantile below 5ms
	// can be read.
	httpRequestDuration = prometheus.NewHistogramVec(prometheus.HistogramOpts{
		Name:    "http_server_request_duration_seconds",
		Help:    "Duration of HTTP server requests in seconds.",
		Buckets: []float64{.0001, .00025, .0005, .001, .0025, .005, .01, .025, .05, .075, .1, .25, .5, .75, 1, 2.5, 5, 7.5, 10},
	}, []string{"http_request_method", "http_route", "http_response_status_code", "app"})
)

func init() {
	prometheus.MustRegister(httpRequestDuration)
}

func main() {
	// APP_VERSION overrides the -ldflags build stamp so two Deployments of one
	// image can present distinct identities - what a mesh canary splits on, and
	// what /version must report for the split to be observable. Applied here,
	// not as an initializer: the linker's -X cannot set a var that has one.
	if v := os.Getenv("APP_VERSION"); v != "" {
		version = v
	}

	readinessFailure := getEnv("READINESS_FAILURE", "false") == "true"
	flag.BoolFunc("failure", "Simulate readiness check failure", func(s string) error {
		v, err := strconv.ParseBool(s)
		if err != nil {
			return err
		}
		simulateFailure.Store(v)
		return nil
	})
	flag.Parse()

	simulateFailure.Store(readinessFailure)

	// Structured logger
	logLevel := slog.LevelInfo
	if getEnv("LOG_LEVEL", "info") == "debug" {
		logLevel = slog.LevelDebug
	}
	logger = slog.New(slog.NewJSONHandler(os.Stdout, &slog.HandlerOptions{Level: logLevel}))
	slog.SetDefault(logger)

	// OpenTelemetry tracing (optional - only if endpoint configured)
	var tp *sdktrace.TracerProvider
	if otelEndpoint != "" {
		var err error
		tp, err = initTracer()
		if err != nil {
			logger.Warn("failed to init tracer, continuing without tracing", "error", err)
		} else {
			defer func() {
				ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
				defer cancel()
				tp.Shutdown(ctx)
			}()
		}
	}
	tracer = otel.Tracer(serviceName)
	resolveMode, resolveErr := parseUpstreamResolve(os.Getenv("UPSTREAM_RESOLVE"))
	if resolveErr != nil {
		logger.Error("invalid upstream configuration", "error", resolveErr)
		os.Exit(1)
	}
	pinned := ""
	if resolveMode == resolveOnce && upstreamURL != "" {
		pinned = resolveUpstreamOnce(context.Background(), upstreamURL)
	}
	target := ""
	if pinned != "" {
		host, port, _ := upstreamHostPort(upstreamURL)
		target = net.JoinHostPort(host, port)
	}
	upstreamClient.Transport = newUpstreamTransport(target, pinned)
	if otelEndpoint != "" {
		upstreamClient.Transport = otelhttp.NewTransport(upstreamClient.Transport)
	}
	if cpuWorkMS > 0 {
		calibrateWork()
	}

	var dbErr error
	if db, dbErr = configureDatabase(context.Background(), databaseURL, os.Getenv("DB_POOL_SIZE")); dbErr != nil {
		logger.Error("invalid database configuration", "error", dbErr)
		os.Exit(1)
	}
	if db != nil {
		defer db.close()
		prometheus.MustRegister(newPoolCollector(db))
	}

	// Routes
	mux := http.NewServeMux()
	mux.HandleFunc("/health", handleHealth)
	mux.HandleFunc("/ready", handleReady)
	mux.HandleFunc("/version", handleVersion)
	mux.HandleFunc("/stream", handleStream)
	mux.HandleFunc("/toggle-failure", handleToggleFailure)
	mux.Handle("/metrics", promhttp.Handler())
	mux.HandleFunc("/", handleRoot)

	// Middleware order matters: otelhttp is outermost so the access log and the
	// metrics middleware both run inside a live span (the log line can carry the
	// trace ID). Previously otelhttp replaced the access-log wrapper entirely,
	// so turning tracing on silently deleted every request log.
	var handler http.Handler = accessLog(mux)
	handler = instrument(handler)
	if otelEndpoint != "" {
		handler = otelhttp.NewHandler(handler, "http",
			otelhttp.WithSpanNameFormatter(func(_ string, r *http.Request) string {
				return r.Method + " " + routeLabel(r.URL.Path)
			}),
			// Don't trace scrapes and probes. They run on a fixed interval
			// forever, so tracing them buries real request traces in noise.
			otelhttp.WithFilter(func(r *http.Request) bool {
				return !isInfraPath(r.URL.Path)
			}),
		)
	}

	server := &http.Server{
		Addr:         ":" + port,
		Handler:      handler,
		ReadTimeout:  10 * time.Second,
		WriteTimeout: writeTimeout,
		IdleTimeout:  60 * time.Second,
	}

	sigChan := make(chan os.Signal, 1)
	signal.Notify(sigChan, syscall.SIGINT, syscall.SIGTERM)

	if !waitBeforeServing(startupDelay, sigChan) {
		logger.Info("received signal while starting, exiting")
		return
	}

	go func() {
		logger.Info("server starting", "port", port, "service", serviceName, "simulateFailure", simulateFailure.Load(),
			"upstream", upstreamURL, "cpuWorkMs", cpuWorkMS, "database", db != nil)
		if otelEndpoint != "" {
			logger.Info("tracing enabled", "endpoint", otelEndpoint)
		}
		if err := server.ListenAndServe(); err != nil && err != http.ErrServerClosed {
			logger.Error("server error", "error", err)
			os.Exit(1)
		}
	}()

	sig := <-sigChan
	logger.Info("received signal, shutting down", "signal", sig)

	ctx, cancel := context.WithTimeout(context.Background(), shutdownTimeout)
	defer cancel()

	if err := server.Shutdown(ctx); err != nil {
		logger.Error("shutdown error", "error", err)
		os.Exit(1)
	}

	logger.Info("server stopped")
}

func initTracer() (*sdktrace.TracerProvider, error) {
	ctx := context.Background()

	exporter, err := otlptracehttp.New(ctx, otlptracehttp.WithInsecure())
	if err != nil {
		return nil, err
	}

	res, err := resource.New(ctx,
		resource.WithAttributes(
			semconv.ServiceName(serviceName),
			semconv.ServiceVersion(version),
		),
	)
	if err != nil {
		return nil, err
	}

	tp := sdktrace.NewTracerProvider(
		sdktrace.WithBatcher(exporter),
		sdktrace.WithResource(res),
		sdktrace.WithSampler(sdktrace.AlwaysSample()),
	)
	otel.SetTracerProvider(tp)
	otel.SetTextMapPropagator(propagation.NewCompositeTextMapPropagator(
		propagation.TraceContext{},
		propagation.Baggage{},
	))

	return tp, nil
}

func handleRoot(w http.ResponseWriter, r *http.Request) {
	if r.URL.Path != "/" {
		http.NotFound(w, r)
		return
	}
	ctx, span := tracer.Start(r.Context(), "build-service-index")
	defer span.End()

	doWork(cpuWorkMS)
	body := map[string]interface{}{
		"service":         serviceName,
		"version":         version,
		"releaseNote":     releaseNote,
		"env":             getEnv("ENV_NAME", "unknown"),
		"simulateFailure": simulateFailure.Load(),
		"endpoints": []string{
			"/health          - Health check (200; 503 when HEALTH_CHECK_DATABASE is on and the database does not answer)",
			"/ready           - Readiness check (503 when failure simulated)",
			"/toggle-failure  - Toggle readiness failure simulation",
			"/version         - Build version info and supported features",
			"/stream          - Server-sent events, one line a second (?seconds=N, default 30, max 900)",
			"/metrics         - Prometheus metrics",
		},
	}
	if upstreamURL != "" {
		code, err := callUpstream(ctx, upstreamTimeout)
		if err != nil {
			logger.Warn("upstream call failed", "upstream", upstreamURL, "error", err)
			respondJSON(w, http.StatusBadGateway, map[string]string{"error": "upstream: " + err.Error()})
			return
		}
		body["upstreamStatus"] = code
	}
	if db != nil {
		if err := db.ping(ctx); err != nil {
			logger.Warn("database query failed", "error", err)
			respondJSON(w, http.StatusInternalServerError, map[string]string{"error": "database: " + err.Error()})
			return
		}
		body["database"] = "ok"
	}
	encoded, _ := json.Marshal(body)
	responses.add(encoded)
	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(http.StatusOK)
	_, _ = w.Write(append(encoded, '\n'))
}

// responseCacheEntryBytes is the memory one cached response takes.
const responseCacheEntryBytes = 16 << 10

// responseCache keeps the most recent responses in a fixed-size ring. A nil
// cache keeps nothing.
type responseCache struct {
	mu      sync.Mutex
	entries [][]byte
	next    int
}

// newResponseCache returns a cache holding at most mb MiB, or nil when mb is 0.
func newResponseCache(mb int) *responseCache {
	n := (mb << 20) / responseCacheEntryBytes
	if n <= 0 {
		return nil
	}
	return &responseCache{entries: make([][]byte, n)}
}

// add stores body, repeated to fill a whole entry so every page of it is
// written and counts against the container's memory.
func (c *responseCache) add(body []byte) {
	if c == nil || len(body) == 0 {
		return
	}
	entry := make([]byte, responseCacheEntryBytes)
	for i := 0; i < len(entry); i += copy(entry[i:], body) {
	}
	c.mu.Lock()
	c.entries[c.next] = entry
	c.next = (c.next + 1) % len(c.entries)
	c.mu.Unlock()
}

// heldBytes is the memory the cache holds now.
func (c *responseCache) heldBytes() int {
	if c == nil {
		return 0
	}
	c.mu.Lock()
	defer c.mu.Unlock()
	held := 0
	for _, e := range c.entries {
		held += len(e)
	}
	return held
}

// statusRecorder captures the response status so the access log can report it.
type statusRecorder struct {
	http.ResponseWriter
	status int
}

func (r *statusRecorder) WriteHeader(code int) {
	r.status = code
	r.ResponseWriter.WriteHeader(code)
}

// Unwrap lets http.ResponseController reach the real writer for flushes and
// deadlines.
func (r *statusRecorder) Unwrap() http.ResponseWriter { return r.ResponseWriter }

// isInfraPath reports whether a path is kubelet/Prometheus traffic rather than a
// real request: scraped or probed on a timer, and noise in logs and traces.
func isInfraPath(path string) bool {
	switch path {
	case "/health", "/ready", "/metrics":
		return true
	}
	return false
}

// accessLog logs one structured line per non-probe request at Info level, so
// load from the traffic generator (or any client) shows up in `kubectl logs`.
func accessLog(next http.Handler) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if isInfraPath(r.URL.Path) {
			next.ServeHTTP(w, r)
			return
		}
		start := time.Now()
		rec := &statusRecorder{ResponseWriter: w, status: http.StatusOK}
		next.ServeHTTP(rec, r)
		attrs := []any{
			"method", r.Method,
			"path", r.URL.Path,
			"status", rec.status,
			"durationMs", time.Since(start).Milliseconds(),
			"remote", r.RemoteAddr,
		}
		// Grafana's Loki datasource turns these into a link straight to the trace.
		if sc := trace.SpanContextFromContext(r.Context()); sc.IsValid() {
			attrs = append(attrs, "trace_id", sc.TraceID().String(), "span_id", sc.SpanID().String())
		}
		logger.Info("request", attrs...)
	})
}

func handleVersion(w http.ResponseWriter, r *http.Request) {
	respondJSON(w, http.StatusOK, map[string]any{
		"features":    features,
		"app":         serviceName,
		"version":     version,
		"commit":      commit,
		"buildDate":   buildDate,
		"releaseNote": releaseNote,
		"env":         getEnv("ENV_NAME", "unknown"),
	})
}

func handleHealth(w http.ResponseWriter, r *http.Request) {
	_, span := tracer.Start(r.Context(), "health-check")
	defer span.End()

	logger.Debug("health check", "remote", r.RemoteAddr)
	if err := checkHealthDatabase(r.Context()); err != nil {
		logger.Warn("health check failed", "check", "database", "error", err)
		respondJSON(w, http.StatusServiceUnavailable, map[string]string{
			"status": "unhealthy",
			"check":  "database",
			"error":  "database: " + err.Error(),
		})
		return
	}
	respondJSON(w, http.StatusOK, map[string]string{"status": "ok"})
}

func handleReady(w http.ResponseWriter, r *http.Request) {
	_, span := tracer.Start(r.Context(), "readiness-check")
	defer span.End()

	if simulateFailure.Load() {
		span.SetAttributes(attribute.Bool("ready", false))
		logger.Warn("readiness check failed (simulated)", "remote", r.RemoteAddr)
		respondJSON(w, http.StatusServiceUnavailable, map[string]string{
			"status": "not_ready",
			"reason": "simulated failure",
		})
		return
	}

	span.SetAttributes(attribute.Bool("ready", true))
	logger.Debug("readiness check passed", "remote", r.RemoteAddr)
	body := map[string]string{"status": "ready"}
	// The upstream's state is reported, not gated on: failing readiness on a
	// dependency would take every replica out of the Service at once.
	if upstreamURL != "" {
		body["upstream"] = "ok"
		if _, err := callUpstream(r.Context(), readyUpstreamTimeout); err != nil {
			logger.Warn("upstream check failed", "upstream", upstreamURL, "error", err)
			body["upstream"] = err.Error()
		}
	}
	// Only whether a database is set: a database outage must not take every
	// replica out of the Service.
	if db != nil {
		body["database"] = "configured"
	}
	respondJSON(w, http.StatusOK, body)
}

func handleToggleFailure(w http.ResponseWriter, r *http.Request) {
	prev := simulateFailure.Load()
	simulateFailure.Store(!prev)
	current := simulateFailure.Load()

	logger.Info("failure simulation toggled", "previous", prev, "current", current)
	respondJSON(w, http.StatusOK, map[string]string{
		"simulateFailure": strconv.FormatBool(current),
		"message":         "Readiness failure simulation toggled. Hit /ready to test.",
	})
}

// knownRoutes bounds the "path" label. An unbounded label (raw r.URL.Path) lets
// any client create a new time series per URL and blow up Prometheus cardinality.
var knownRoutes = map[string]bool{
	"/": true, "/health": true, "/ready": true, "/version": true,
	"/toggle-failure": true, "/metrics": true, "/stream": true,
}

func routeLabel(path string) string {
	if knownRoutes[path] {
		return path
	}
	return "other"
}

// instrument meters EVERY request. Metrics used to be recorded per handler,
// which meant a route added without its own recordMetrics call - as "/" was -
// generated traffic that no dashboard could see.
func instrument(next http.Handler) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path == "/metrics" {
			next.ServeHTTP(w, r)
			return
		}
		start := time.Now()
		rec := &statusRecorder{ResponseWriter: w, status: http.StatusOK}
		next.ServeHTTP(rec, r)

		route := routeLabel(r.URL.Path)
		elapsed := time.Since(start).Seconds()
		httpRequestDuration.WithLabelValues(r.Method, route, strconv.Itoa(rec.status), serviceName).Observe(elapsed)
	})
}

func respondJSON(w http.ResponseWriter, status int, data interface{}) {
	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(status)
	json.NewEncoder(w).Encode(data)
}

func getEnv(key, defaultVal string) string {
	if value, ok := os.LookupEnv(key); ok {
		return value
	}
	return defaultVal
}

func getDurationEnv(key string, defaultVal time.Duration) time.Duration {
	if value, ok := os.LookupEnv(key); ok {
		if duration, err := time.ParseDuration(value); err == nil {
			return duration
		}
	}
	return defaultVal
}

// callUpstream GETs UPSTREAM_URL within timeout and returns its status code.
// An answer of 500 or above is an error, as is a call that does not complete.
func callUpstream(ctx context.Context, timeout time.Duration) (int, error) {
	ctx, cancel := context.WithTimeout(ctx, timeout)
	defer cancel()
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, upstreamURL, nil)
	if err != nil {
		return 0, fmt.Errorf("build request to %s: %w", upstreamURL, err)
	}
	resp, err := upstreamClient.Do(req)
	if err != nil {
		return 0, err
	}
	defer resp.Body.Close()
	_, _ = io.Copy(io.Discard, resp.Body)
	if resp.StatusCode >= http.StatusInternalServerError {
		return resp.StatusCode, fmt.Errorf("%s answered %d", upstreamURL, resp.StatusCode)
	}
	return resp.StatusCode, nil
}

// waitBeforeServing sleeps for d before the listener opens. It returns false
// when a signal arrives first, so a pod stopped mid-start exits at once.
func waitBeforeServing(d time.Duration, sig <-chan os.Signal) bool {
	if d <= 0 {
		return true
	}
	logger.Info("warming up before listening", "seconds", d.Seconds())
	select {
	case <-time.After(d):
		return true
	case <-sig:
		return false
	}
}

// calibrateWork measures how many work rounds fill a millisecond here, so
// CPU_WORK_MS is a fixed amount of CPU work: a throttled pod takes longer to
// do it, which is what a CPU limit does to real request handling.
func calibrateWork() {
	const sample = 20 * time.Millisecond
	rounds := int64(0)
	start := time.Now()
	for time.Since(start) < sample {
		workRound()
		rounds++
	}
	workPerMS.Store(max(1, rounds/sample.Milliseconds()))
}

// doWork does ms milliseconds of calibrated CPU work.
func doWork(ms int) {
	for i := int64(0); i < int64(ms)*workPerMS.Load(); i++ {
		workRound()
	}
}

// workRound is a fixed slice of integer arithmetic. Its result is stored so
// the compiler cannot drop the loop.
func workRound() {
	x := workSink.Load() | 1
	for range 1000 {
		x = x*6364136223846793005 + 1442695040888963407
	}
	workSink.Store(x)
}

func getIntEnv(key string, defaultVal int) int {
	if value, ok := os.LookupEnv(key); ok {
		if n, err := strconv.Atoi(value); err == nil && n >= 0 {
			return n
		}
	}
	return defaultVal
}
