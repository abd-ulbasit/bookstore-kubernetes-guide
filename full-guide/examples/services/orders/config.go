package main

import (
	"fmt"
	"slices"
	"strconv"
	"strings"
	"time"
)

// config holds most limits of the service; the HTTP server's header and size
// limits and the shutdown join are constants in shutdown.go and server.go. A
// limit that is not written down is a limit of "unlimited".
type config struct {
	Addr        string
	DSN         string
	AMQPURL     string
	PublicEdge  bool // callers are untrusted: start a new trace, link theirs
	PoolSize    int
	DBWork      time.Duration // lab knob: extra time every statement takes
	CacheTTL    time.Duration
	MaxInFlight int
	MaxQueue    int
	MaxStreams  int

	// The budget of one request. See orders_test.go for the arithmetic.
	BodyTimeout    time.Duration // reading the request body
	QueueWait      time.Duration // waiting for an in-flight slot
	AcquireTimeout time.Duration // waiting for a pool connection
	QueryTimeout   time.Duration // one SQL statement
	RequestTimeout time.Duration // everything the caller is still waiting for
	PublishTimeout time.Duration // the event, after the order is stored
	SettleTimeout  time.Duration // recording how the publish ended
	WriteTimeout   time.Duration // each write of a streamed answer

	// Shutdown.
	DrainDelay      time.Duration // keep serving while endpoints are removed
	ShutdownTimeout time.Duration // then wait this long for requests in flight

	broken []string
}

// The faults BROKEN can switch back on, so that the same load can be run
// before and after each repair. Never set it outside a lab.
var faults = []string{
	"no-read-limit", "global-write-timeout", "no-deadline", "no-pool-limit",
	"dial-per-publish", "no-admission", "no-coalesce", "naive-shutdown",
}

func (c config) isBroken(fault string) bool { return slices.Contains(c.broken, fault) }

func defaultConfig() config {
	return config{
		Addr: ":8080", PublicEdge: true, PoolSize: 8, CacheTTL: 30 * time.Second,
		MaxInFlight: 8, MaxQueue: 16, MaxStreams: 100,
		BodyTimeout: time.Second, QueueWait: 100 * time.Millisecond,
		AcquireTimeout: 200 * time.Millisecond, QueryTimeout: 800 * time.Millisecond,
		RequestTimeout: 3 * time.Second, PublishTimeout: time.Second,
		SettleTimeout: 500 * time.Millisecond, WriteTimeout: 2 * time.Second,
		DrainDelay: 5 * time.Second, ShutdownTimeout: 10 * time.Second,
	}
}

// loadConfig reads the environment. getenv is a parameter for the tests.
func loadConfig(getenv func(string) string) (config, error) {
	c := defaultConfig()
	if v := getenv("ADDR"); v != "" {
		c.Addr = v
	}
	c.DSN, c.AMQPURL = getenv("DB_DSN"), getenv("AMQP_URL")
	c.PublicEdge = getenv("PUBLIC_EDGE") != "false"

	// A misspelt or negative value stops the start. Falling back to a default
	// would run a service whose limits are not the ones its manifest states.
	for name, dst := range map[string]*int{
		"POOL_SIZE": &c.PoolSize, "MAX_IN_FLIGHT": &c.MaxInFlight,
		"MAX_QUEUE": &c.MaxQueue,
	} {
		if v := getenv(name); v != "" {
			n, err := strconv.Atoi(v)
			if err != nil || n < 1 {
				return c, fmt.Errorf("%s must be a whole number above 0", name)
			}
			*dst = n
		}
	}
	for name, dst := range map[string]*time.Duration{
		"DB_WORK": &c.DBWork, "CACHE_TTL": &c.CacheTTL,
		"REQUEST_TIMEOUT": &c.RequestTimeout, "DRAIN_DELAY": &c.DrainDelay,
		"SHUTDOWN_TIMEOUT": &c.ShutdownTimeout,
	} {
		if v := getenv(name); v != "" {
			d, err := time.ParseDuration(v)
			if err != nil || d < 0 {
				return c, fmt.Errorf("%s must be a duration such as 500ms", name)
			}
			*dst = d
		}
	}
	for f := range strings.SplitSeq(getenv("BROKEN"), ",") {
		if f == "" {
			continue
		}
		if !slices.Contains(faults, f) {
			return c, fmt.Errorf("unknown fault in BROKEN: %q", f)
		}
		c.broken = append(c.broken, f)
	}
	return c.withFaults(), nil
}

// withFaults removes the limits that the chosen faults are about.
func (c config) withFaults() config {
	if c.isBroken("no-read-limit") {
		c.BodyTimeout = 0
	}
	if c.isBroken("no-deadline") {
		c.RequestTimeout, c.AcquireTimeout, c.QueryTimeout = 0, 0, 0
	}
	if c.isBroken("no-pool-limit") {
		// The pool wait is bounded only by the request deadline.
		c.AcquireTimeout = 0
	}
	if c.isBroken("naive-shutdown") {
		c.DrainDelay = 0
	}
	return c
}
