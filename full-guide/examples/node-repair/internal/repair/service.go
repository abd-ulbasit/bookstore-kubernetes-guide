package repair

import (
	"context"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"strings"
	"time"
)

type State string

const (
	Running State = "running"
	Done    State = "done"
	Failed  State = "failed"
)

// Service is whatever repairs a node: a vendor's API, a reboot operator, a
// ticket queue. Repair must be idempotent in key: it starts the repair on the
// first call with a key and reports on that one repair afterwards.
type Service interface {
	Repair(ctx context.Context, key, node string) (State, error)
}

// HTTP talks to a Service with PUT /repairs/{key}.
type HTTP struct{ BaseURL string }

var httpClient = &http.Client{Timeout: 10 * time.Second}

func (h HTTP) Repair(ctx context.Context, key, node string) (State, error) {
	req, err := http.NewRequestWithContext(ctx, http.MethodPut,
		h.BaseURL+"/repairs/"+url.PathEscape(key), strings.NewReader(fmt.Sprintf(`{"node":%q}`, node)))
	if err != nil {
		return "", err
	}
	res, err := httpClient.Do(req)
	if err != nil {
		return "", err
	}
	defer func() { _ = res.Body.Close() }()
	if res.StatusCode != http.StatusOK {
		return "", fmt.Errorf("repair service: %s", res.Status)
	}
	var body struct{ State State }
	if err := json.NewDecoder(io.LimitReader(res.Body, 4096)).Decode(&body); err != nil {
		return "", err
	}
	return body.State, nil
}
