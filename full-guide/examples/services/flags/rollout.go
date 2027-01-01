package books

import (
	"context"

	"github.com/open-feature/go-sdk/openfeature"
)

// The flag keys. flaglint reads these constants and compares them with
// flags.json.
const (
	FlagNewEngine     = "search-new-engine"
	FlagSearchEnabled = "search-enabled"
)

// Request is what the flag rules may look at: an opaque user id, the tenant and
// the request id. No name and no email address leaves the service.
type Request struct{ User, Tenant, ID string }

func (r Request) evaluation() openfeature.EvaluationContext {
	return openfeature.NewEvaluationContext(r.User,
		map[string]any{"tenant": r.Tenant, "requestId": r.ID})
}

// Flags is the only place that reads flags.
type Flags struct {
	client *openfeature.Client
	// killDefault is what SearchEnabled returns when the flag cannot be read.
	killDefault bool
}

// NewFlags wraps an OpenFeature client.
func NewFlags(client *openfeature.Client, killDefault bool) *Flags {
	return &Flags{client: client, killDefault: killDefault}
}

// Engine picks the engine for one request. The default is false: a flag that
// cannot be read never exposes the new code.
func (f *Flags) Engine(ctx context.Context, r Request) Engine {
	if f.client.Boolean(ctx, FlagNewEngine, false, r.evaluation()) {
		return New
	}
	return Old
}

// SearchEnabled is the kill switch. Its default is true, so that losing the flag
// service does not take search down with it.
func (f *Flags) SearchEnabled(ctx context.Context, r Request) bool {
	return f.client.Boolean(ctx, FlagSearchEnabled, f.killDefault, r.evaluation())
}
