package stockwatch

import (
	"encoding/base64"
	"encoding/binary"
	"errors"
)

// A resume token names one position in one change log. The epoch identifies the
// log: a server that starts with a new log counts from 1 again, and without the
// epoch an old token would silently skip everything below its number.
//
// Clients must treat the string as opaque, so the layout can change.
type token struct {
	epoch uint64
	seq   uint64
}

const (
	tokenVersion = 1
	tokenBytes   = 17
)

var errBadToken = errors.New("malformed resume token")

func (t token) String() string {
	b := make([]byte, tokenBytes)
	b[0] = tokenVersion
	binary.BigEndian.PutUint64(b[1:], t.epoch)
	binary.BigEndian.PutUint64(b[9:], t.seq)
	return base64.RawURLEncoding.EncodeToString(b)
}

// parseToken reads input that comes from the network, so it checks the length
// before it decodes. Strict refuses a second spelling of the same bytes.
func parseToken(s string) (token, error) {
	enc := base64.RawURLEncoding.Strict()
	if len(s) != enc.EncodedLen(tokenBytes) {
		return token{}, errBadToken
	}
	b, err := enc.DecodeString(s)
	if err != nil || len(b) != tokenBytes || b[0] != tokenVersion {
		return token{}, errBadToken
	}
	return token{binary.BigEndian.Uint64(b[1:]), binary.BigEndian.Uint64(b[9:])}, nil
}
