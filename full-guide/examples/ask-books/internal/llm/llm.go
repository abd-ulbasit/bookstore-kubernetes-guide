// Package llm talks to llama.cpp servers through their OpenAI-shaped API.
package llm

import (
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"io"
	"math"
	"net/http"
)

// Client is one model server. The deadline of a call is the context's.
type Client struct{ URL string }

// Embed returns one vector of length 1 for each text, in the order given.
func (c Client) Embed(ctx context.Context, texts []string) ([][]float32, error) {
	var out struct {
		Data []struct {
			Index     int       `json:"index"`
			Embedding []float32 `json:"embedding"`
		} `json:"data"`
	}
	if err := c.post(ctx, "/v1/embeddings", map[string]any{"input": texts}, &out); err != nil {
		return nil, err
	}
	vectors := make([][]float32, len(texts))
	for _, d := range out.Data {
		if d.Index < 0 || d.Index >= len(texts) {
			return nil, fmt.Errorf("embedding index %d out of range", d.Index)
		}
		vectors[d.Index] = unit(d.Embedding)
	}
	for _, v := range vectors {
		if v == nil {
			return nil, fmt.Errorf("%d texts, %d vectors", len(texts), len(out.Data))
		}
	}
	return vectors, nil
}

// Chat asks for one answer. Temperature 0 and a fixed seed, so that the same
// request to the same server gives the same words as far as the server can.
// The token limit bounds what a hostile passage can make the model write.
func (c Client) Chat(ctx context.Context, system, user string) (string, error) {
	var out struct {
		Choices []struct {
			Message struct {
				Content string `json:"content"`
			} `json:"message"`
		} `json:"choices"`
	}
	err := c.post(ctx, "/v1/chat/completions", map[string]any{
		"messages": []map[string]string{
			{"role": "system", "content": system},
			{"role": "user", "content": user},
		},
		"max_tokens": 60, "temperature": 0, "seed": 1,
		// Qwen3-style templates think aloud unless told not to; others ignore it.
		"chat_template_kwargs": map[string]any{"enable_thinking": false},
	}, &out)
	if err != nil {
		return "", err
	}
	if len(out.Choices) == 0 {
		return "", fmt.Errorf("no choices in the answer")
	}
	return out.Choices[0].Message.Content, nil
}

func (c Client) post(ctx context.Context, path string, in, out any) error {
	body, err := json.Marshal(in)
	if err != nil {
		return err
	}
	req, err := http.NewRequestWithContext(ctx, http.MethodPost, c.URL+path, bytes.NewReader(body))
	if err != nil {
		return err
	}
	req.Header.Set("Content-Type", "application/json")
	resp, err := http.DefaultClient.Do(req)
	if err != nil {
		return err
	}
	defer func() { _ = resp.Body.Close() }()
	if resp.StatusCode != http.StatusOK {
		// The body is not copied into the error: it can quote the request,
		// and errors end up in logs.
		return fmt.Errorf("%s: status %d", path, resp.StatusCode)
	}
	return json.NewDecoder(io.LimitReader(resp.Body, 16<<20)).Decode(out)
}

// unit scales v to length 1, so that cosine distance means the same for every
// model.
func unit(v []float32) []float32 {
	var sum float64
	for _, x := range v {
		sum += float64(x) * float64(x)
	}
	if sum == 0 {
		return v
	}
	n := float32(math.Sqrt(sum))
	for i := range v {
		v[i] /= n
	}
	return v
}
