package gateway

import (
	"bufio"
	"bytes"
	"errors"
	"io"
	"strings"
	"testing"
)

func TestEvents(t *testing.T) {
	for _, tc := range []struct {
		name, in            string
		events, pieces, out int
		done                bool
		err                 error
	}{
		{"pieces, usage, done", "data: {\"choices\":[{\"delta\":{\"content\":\"a\"}}]}\n\ndata: {\"usage\":{\"completion_tokens\":7}}\n\ndata: [DONE]\n\n", 3, 1, 7, true, io.EOF},
		{"role only is no piece", "data: {\"choices\":[{\"delta\":{\"role\":\"assistant\"}}]}\n\n", 1, 0, 0, false, io.EOF},
		{"CRLF", "data: [DONE]\r\n\r\n", 1, 0, 0, true, io.EOF},
		{"comment and extra blank lines", ": keep-alive\n\n\n\n", 1, 0, 0, false, io.EOF},
		{"cut before the blank line", "data: {\"choices\"", 0, 0, 0, false, io.EOF},
		{"not JSON", "data: hello\n\n", 1, 0, 0, false, io.EOF},
		{"one huge line", "data: " + strings.Repeat("x", maxEvent), 0, 0, 0, false, bufio.ErrTooLong},
		{"many lines, one event", strings.Repeat("data: x\n", maxEvent/8+1), 0, 0, 0, false, bufio.ErrTooLong},
	} {
		r := newEventReader(strings.NewReader(tc.in))
		var events, pieces, out int
		var done bool
		for {
			ev, err := r.next()
			if err != nil {
				if !errors.Is(err, tc.err) {
					t.Errorf("%s: error %v", tc.name, err)
				}
				break
			}
			events++
			if ev.piece {
				pieces++
			}
			if ev.usage != nil {
				out = ev.usage.Completion
			}
			done = done || ev.done
		}
		if events != tc.events || pieces != tc.pieces || out != tc.out || done != tc.done {
			t.Errorf("%s: %d events, %d pieces, usage %d, done %v", tc.name, events, pieces, out, done)
		}
	}
}

// Whatever the model server sends, the reader ends, keeps each event within
// bounds and only ever forwards whole events.
func FuzzEvents(f *testing.F) {
	f.Add([]byte("data: {\"choices\":[{\"delta\":{\"content\":\"a\"}}]}\n\ndata: [DONE]\n\n"))
	f.Add([]byte("data:\r\n\r\n: c\n\ndata: {"))
	f.Fuzz(func(t *testing.T, in []byte) {
		r := newEventReader(bytes.NewReader(in))
		for {
			ev, err := r.next()
			if err != nil {
				return
			}
			if len(ev.raw) > maxEvent+1 || !bytes.HasSuffix(ev.raw, []byte("\n\n")) {
				t.Fatalf("bad event %q", ev.raw)
			}
		}
	})
}
