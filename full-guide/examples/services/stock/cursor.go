package main

import (
	"encoding/base64"
	"errors"
	"strconv"
	"strings"
	"time"
)

// cursor is the last row of a page: the next page starts after it in
// (created_at, id) order. It is opaque to the caller so that the columns can
// change without breaking anyone.
type cursor struct {
	Created time.Time
	ID      int64
}

var errCursor = errors.New("invalid cursor")

func (c cursor) encode() string {
	raw := strconv.FormatInt(c.Created.UnixMicro(), 10) + "." + strconv.FormatInt(c.ID, 10)
	return base64.RawURLEncoding.EncodeToString([]byte(raw))
}

// maxMicro is the last microsecond of the year 9999.
const maxMicro = 253402300799999999

// decodeCursor reads a value a caller sent, so it trusts nothing about it. It
// accepts exactly what encode produces. A cursor carries no tenant: a forged one
// only moves the caller inside their own rows.
func decodeCursor(s string) (cursor, error) {
	if len(s) > 64 {
		return cursor{}, errCursor
	}
	raw, err := base64.RawURLEncoding.Strict().DecodeString(s)
	if err != nil {
		return cursor{}, errCursor
	}
	at, id, ok := strings.Cut(string(raw), ".")
	if !ok {
		return cursor{}, errCursor
	}
	micro, err1 := strconv.ParseInt(at, 10, 64)
	n, err2 := strconv.ParseInt(id, 10, 64)
	if err1 != nil || err2 != nil || micro < 0 || micro > maxMicro || n < 1 {
		return cursor{}, errCursor
	}
	c := cursor{Created: time.UnixMicro(micro).UTC(), ID: n}
	// One spelling for each position: no "+5", no "005", no newline in the base64.
	if c.encode() != s {
		return cursor{}, errCursor
	}
	return c, nil
}
