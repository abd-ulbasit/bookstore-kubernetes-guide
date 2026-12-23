package consumer

import (
	"bytes"
	"embed"
	"encoding/json"
	"fmt"

	"github.com/santhosh-tekuri/jsonschema/v6"
)

// Event is one order event. Release 1 of the producer writes amount_cents.
// Release 2 (expand) writes both names. Release 3 (contract) writes only
// total_cents.
type Event struct {
	SchemaVersion int    `json:"schema_version"`
	EventID       string `json:"event_id"`
	Customer      string `json:"customer"`
	AmountCents   int64  `json:"amount_cents,omitempty"`
	TotalCents    int64  `json:"total_cents,omitempty"`
}

// Amount reads the new name first, so that release 2 and 3 agree.
func (e Event) Amount() int64 {
	if e.TotalCents != 0 {
		return e.TotalCents
	}
	return e.AmountCents
}

// Encode is what the producer of a release writes.
func Encode(release int, eventID, customer string, cents int64) []byte {
	e := Event{SchemaVersion: 1, EventID: eventID, Customer: customer}
	if release <= 2 {
		e.AmountCents = cents
	}
	if release >= 2 {
		e.TotalCents = cents
	}
	b, _ := json.Marshal(e) // strings and integers only: cannot fail
	return b
}

//go:embed schema/*.json
var schemas embed.FS

// Decoder turns a payload into an Event, or refuses it.
type Decoder struct {
	release int
	schema  *jsonschema.Schema
}

// NewDecoder returns the decoder of a consumer release. Release 0 is the broken
// one: the code of release 1 with no schema, where a renamed field reads as zero
// with no error.
func NewDecoder(release int) (Decoder, error) {
	if release == 0 {
		return Decoder{}, nil
	}
	name := fmt.Sprintf("schema/order-r%d.json", release)
	raw, err := schemas.ReadFile(name)
	if err != nil {
		return Decoder{}, fmt.Errorf("no schema for release %d: %w", release, err)
	}
	doc, err := jsonschema.UnmarshalJSON(bytes.NewReader(raw))
	if err != nil {
		return Decoder{}, err
	}
	c := jsonschema.NewCompiler()
	if err := c.AddResource(name, doc); err != nil {
		return Decoder{}, err
	}
	s, err := c.Compile(name)
	return Decoder{release: release, schema: s}, err
}

// Decode never returns the validator's message: it can quote the payload, and
// errors end up in logs.
func (d Decoder) Decode(payload []byte) (Event, error) {
	var e Event
	if d.schema != nil {
		doc, err := jsonschema.UnmarshalJSON(bytes.NewReader(payload))
		if err != nil {
			return e, Permanent("malformed")
		}
		if d.schema.Validate(doc) != nil {
			return e, Permanent("schema")
		}
	}
	if json.Unmarshal(payload, &e) != nil {
		return e, Permanent("malformed")
	}
	// One program plays every release here, so it has to forget what the code
	// of release 1 never knew: the new name.
	if d.release < 2 {
		e.TotalCents = 0
	}
	return e, nil
}
