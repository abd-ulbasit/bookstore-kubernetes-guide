package gateway

import (
	"bufio"
	"bytes"
	"encoding/json"
	"io"
)

// maxEvent bounds one server-sent event. A model server that never ends a line
// must not grow the gateway's memory without limit.
const maxEvent = 64 << 10

type event struct {
	raw   []byte // the event's lines, forwarded with LF line ends
	piece bool   // it carries generated text
	done  bool   // data: [DONE]
	usage *usage // the final usage report, when present
}

type usage struct {
	Prompt     int `json:"prompt_tokens"`
	Completion int `json:"completion_tokens"`
}

type eventReader struct{ s *bufio.Scanner }

func newEventReader(r io.Reader) eventReader {
	s := bufio.NewScanner(r)
	s.Buffer(make([]byte, 4096), maxEvent)
	return eventReader{s}
}

// next returns one event, which ends at a blank line. An event cut off before
// its blank line is dropped: forwarding half of it would corrupt the stream.
func (e eventReader) next() (event, error) {
	var ev event
	for e.s.Scan() {
		line := e.s.Bytes()
		if len(line) == 0 {
			if len(ev.raw) == 0 {
				continue
			}
			ev.raw = append(ev.raw, '\n')
			return ev, nil
		}
		if len(ev.raw)+len(line) > maxEvent {
			return event{}, bufio.ErrTooLong
		}
		ev.raw = append(append(ev.raw, line...), '\n')
		if data, ok := bytes.CutPrefix(line, []byte("data:")); ok {
			ev.read(bytes.TrimSpace(data))
		}
	}
	if err := e.s.Err(); err != nil {
		return event{}, err
	}
	return event{}, io.EOF
}

func (ev *event) read(data []byte) {
	if string(data) == "[DONE]" {
		ev.done = true
		return
	}
	var chunk struct {
		Choices []struct {
			Delta struct {
				Content string `json:"content"`
			} `json:"delta"`
		} `json:"choices"`
		Usage *usage `json:"usage"`
	}
	if json.Unmarshal(data, &chunk) != nil {
		return // passed through as it came; the client judges it
	}
	ev.usage = chunk.Usage
	for _, c := range chunk.Choices {
		ev.piece = ev.piece || c.Delta.Content != ""
	}
}
