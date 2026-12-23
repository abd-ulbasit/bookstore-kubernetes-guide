package consumer

import (
	"context"
	"errors"
	"fmt"
	"io"
	"net"
	"testing"

	"github.com/jackc/pgx/v5/pgconn"
)

func TestClassify(t *testing.T) {
	for name, tc := range map[string]struct {
		err   error
		kind  Kind
		class string
	}{
		"schema":            {Permanent("schema"), Bad, "schema"},
		"foreign key":       {&pgconn.PgError{Code: "23503"}, Bad, "constraint"},
		"numeric range":     {&pgconn.PgError{Code: "22003"}, Bad, "constraint"},
		"serialization":     {&pgconn.PgError{Code: "40001"}, Temporary, "database"},
		"admin shutdown":    {&pgconn.PgError{Code: "57P01"}, Down, "database-down"},
		"too many clients":  {&pgconn.PgError{Code: "53300"}, Down, "database-down"},
		"connection broken": {fmt.Errorf("query: %w", io.ErrUnexpectedEOF), Down, "database-down"},
		"dial refused":      {&net.OpError{Op: "dial", Err: errors.New("refused")}, Down, "database-down"},
		"message deadline":  {fmt.Errorf("charge: %w", context.DeadlineExceeded), Temporary, "timeout"},
		"anything else":     {errors.New("503"), Temporary, "temporary"},
	} {
		if kind, class := Classify(tc.err); kind != tc.kind || class != tc.class {
			t.Errorf("%s: got %d %q, want %d %q", name, kind, class, tc.kind, tc.class)
		}
	}
}
