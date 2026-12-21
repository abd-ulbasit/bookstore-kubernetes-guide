// Package cloud is the controller's client for the fake cloud API: JSON over
// HTTP with a bearer token read from a file on every call, so a rotated token
// is picked up without a restart.
package cloud

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"os"
	"strconv"
	"strings"
	"time"
)

// Error is a non-2xx answer. RetryAfter is the API's Retry-After, if it sent one.
type Error struct {
	Status     int
	RetryAfter time.Duration
	Body       string
}

func (e *Error) Error() string {
	if e.RetryAfter > 0 {
		return fmt.Sprintf("cloud API answered %d (Retry-After %s): %s", e.Status, e.RetryAfter, e.Body)
	}
	return fmt.Sprintf("cloud API answered %d: %s", e.Status, e.Body)
}

func status(err error) int {
	var e *Error
	if errors.As(err, &e) {
		return e.Status
	}
	return 0
}

func IsNotFound(err error) bool    { return status(err) == 404 }
func IsRateLimited(err error) bool { return status(err) == 429 }

type Bucket struct {
	ID            string            `json:"id"`
	Name          string            `json:"name"`
	RetentionDays int               `json:"retentionDays"`
	Tags          map[string]string `json:"tags"`
	State         string            `json:"state"`
}

type Accepted struct {
	Operation  string `json:"operation"`
	ResourceID string `json:"resourceId"`
}

type Client struct {
	BaseURL   string
	TokenFile string
	HTTP      *http.Client
}

func (c *Client) do(ctx context.Context, method, path, key string, in, out any) error {
	var rd io.Reader
	if in != nil {
		b, _ := json.Marshal(in)
		rd = bytes.NewReader(b)
	}
	req, err := http.NewRequestWithContext(ctx, method, c.BaseURL+path, rd)
	if err != nil {
		return err
	}
	tok, err := os.ReadFile(c.TokenFile)
	if err != nil {
		return err
	}
	req.Header.Set("Authorization", "Bearer "+strings.TrimSpace(string(tok)))
	if key != "" {
		req.Header.Set("Idempotency-Key", key)
	}
	hc := c.HTTP
	if hc == nil {
		hc = &http.Client{Timeout: 10 * time.Second}
	}
	resp, err := hc.Do(req)
	if err != nil {
		return err
	}
	defer resp.Body.Close()
	b, _ := io.ReadAll(io.LimitReader(resp.Body, 1<<20))
	if resp.StatusCode/100 != 2 {
		e := &Error{Status: resp.StatusCode, Body: strings.TrimSpace(string(b))}
		if s, err := strconv.Atoi(resp.Header.Get("Retry-After")); err == nil {
			e.RetryAfter = time.Duration(s) * time.Second
		}
		return e
	}
	if out != nil {
		return json.Unmarshal(b, out)
	}
	return nil
}

// CreateBucket asks for a bucket. A non-empty key is sent as Idempotency-Key,
// so a repeat of the same call returns the same operation.
func (c *Client) CreateBucket(ctx context.Context, key, name string, days int, tags map[string]string) (Accepted, error) {
	var a Accepted
	err := c.do(ctx, "POST", "/v1/buckets", key, map[string]any{"name": name, "retentionDays": days, "tags": tags}, &a)
	return a, err
}

func (c *Client) OperationDone(ctx context.Context, id string) (bool, error) {
	var o struct {
		Done bool `json:"done"`
	}
	err := c.do(ctx, "GET", "/v1/operations/"+url.PathEscape(id), "", nil, &o)
	return o.Done, err
}

func (c *Client) GetBucket(ctx context.Context, id string) (*Bucket, error) {
	var b Bucket
	if err := c.do(ctx, "GET", "/v1/buckets/"+url.PathEscape(id), "", nil, &b); err != nil {
		return nil, err
	}
	return &b, nil
}

func (c *Client) FindByTag(ctx context.Context, k, v string) ([]Bucket, error) {
	var l struct {
		Items []Bucket `json:"items"`
	}
	err := c.do(ctx, "GET", "/v1/buckets?tag="+url.QueryEscape(k+"="+v), "", nil, &l)
	return l.Items, err
}

func (c *Client) SetRetention(ctx context.Context, id string, days int) error {
	return c.do(ctx, "PATCH", "/v1/buckets/"+url.PathEscape(id), "", map[string]int{"retentionDays": days}, nil)
}

func (c *Client) DeleteBucket(ctx context.Context, id string) error {
	return c.do(ctx, "DELETE", "/v1/buckets/"+url.PathEscape(id), "", nil, nil)
}
