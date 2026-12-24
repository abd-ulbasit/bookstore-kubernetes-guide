package gateway

import (
	"encoding/json"
	"errors"
	"slices"
)

// forwarded is the allow list of request fields. Anything else is dropped. A
// deny list would have to know every field that multiplies the work (n,
// best_of, max_completion_tokens) in every engine version.
var forwarded = []string{"model", "messages", "temperature", "top_p", "stop", "ignore_eos"}

type completion struct {
	model     string
	maxTokens int
	prompt    int    // estimated prompt tokens
	body      []byte // what the model server gets
}

// estimate is the number of tokens to reserve before the real count is known.
// max_tokens is the worst case the model can produce.
func (c completion) estimate() int { return c.prompt + c.maxTokens }

func (c Config) parse(raw []byte) (completion, error) {
	var in map[string]json.RawMessage
	if err := json.Unmarshal(raw, &in); err != nil {
		return completion{}, errors.New("the body is not a JSON object")
	}
	var out completion
	var stream bool
	_ = json.Unmarshal(in["model"], &out.model)
	_ = json.Unmarshal(in["stream"], &stream)
	_ = json.Unmarshal(in["max_tokens"], &out.maxTokens)
	// The model name becomes a metric label and a span name, so it must come
	// from a fixed set, not from the client.
	if !slices.Contains(c.Models, out.model) {
		return completion{}, errors.New("unknown model")
	}
	if !stream {
		return completion{}, errors.New(`only "stream": true is served`)
	}
	var messages []struct {
		Content string `json:"content"`
	}
	if err := json.Unmarshal(in["messages"], &messages); err != nil || len(messages) == 0 {
		return completion{}, errors.New("messages must be a list with string contents")
	}
	chars := 0
	for _, m := range messages {
		chars += len(m.Content)
	}
	// About four characters to a token in English. It is only a reservation:
	// the model server's usage report replaces it afterwards.
	out.prompt = chars/4 + 1
	if out.maxTokens <= 0 || out.maxTokens > c.MaxTokens {
		out.maxTokens = c.MaxTokens
	}

	send := map[string]any{
		"max_tokens": out.maxTokens,
		"stream":     true,
		// Without this the stream ends with no token counts at all.
		"stream_options": map[string]bool{"include_usage": true},
	}
	for _, f := range forwarded {
		if v, ok := in[f]; ok {
			send[f] = v
		}
	}
	body, err := json.Marshal(send)
	out.body = body
	return out, err
}
