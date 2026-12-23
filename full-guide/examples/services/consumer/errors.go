package consumer

import (
	"context"
	"errors"
	"io"
	"net"
	"strings"

	"github.com/jackc/pgx/v5/pgconn"
)

// Kind says what to do with a failure.
type Kind int

const (
	// Temporary: the same message may succeed later. Retry it, a few times.
	Temporary Kind = iota
	// Bad: this message will never succeed. Do not retry it.
	Bad
	// Down: something every message needs is not there. Not the message's
	// fault: stop consuming and wait.
	Down
)

type permanent string

func (p permanent) Error() string { return "permanent: " + string(p) }

// Permanent marks a message that can never be processed. The class is a short
// fixed word, safe to log and to put in a header.
func Permanent(class string) error { return permanent(class) }

// Classify maps an error to what to do and to a class name. The class is all
// that leaves the process: an error text can quote the payload or a
// connection string.
func Classify(err error) (Kind, string) {
	var (
		p   permanent
		pg  *pgconn.PgError
		ce  *pgconn.ConnectError
		net net.Error
	)
	switch {
	case errors.As(err, &p):
		return Bad, string(p)
	case errors.As(err, &pg):
		switch {
		case strings.HasPrefix(pg.Code, "22"), strings.HasPrefix(pg.Code, "23"): // data exception, constraint
			return Bad, "constraint"
		case strings.HasPrefix(pg.Code, "08"), strings.HasPrefix(pg.Code, "53"), strings.HasPrefix(pg.Code, "57P"):
			return Down, "database-down"
		}
		return Temporary, "database"
	// Before the network cases: a deadline error also satisfies net.Error.
	case errors.Is(err, context.DeadlineExceeded):
		return Temporary, "timeout"
	case errors.As(err, &ce), errors.As(err, &net), errors.Is(err, io.ErrUnexpectedEOF):
		return Down, "database-down"
	}
	return Temporary, "temporary"
}
