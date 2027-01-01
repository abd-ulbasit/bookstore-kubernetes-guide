package books

import (
	"context"
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"testing"

	flagd "github.com/open-feature/go-sdk-contrib/providers/flagd/pkg"
	"github.com/open-feature/go-sdk/openfeature"
)

// load evaluates the real flags.json with one targeting rule added, through the
// same flagd evaluator the service uses in the cluster.
func load(t *testing.T, targeting string) *Flags {
	t.Helper()
	var file map[string]any
	raw, err := os.ReadFile("flags.json")
	if err != nil {
		t.Fatal(err)
	}
	if err := json.Unmarshal(raw, &file); err != nil {
		t.Fatal(err)
	}
	if targeting != "" {
		flag := file["flags"].(map[string]any)[FlagNewEngine].(map[string]any)
		flag["targeting"] = json.RawMessage(targeting)
	}
	raw, _ = json.Marshal(file)
	path := filepath.Join(t.TempDir(), "flags.json")
	if err := os.WriteFile(path, raw, 0o600); err != nil {
		t.Fatal(err)
	}
	provider, err := flagd.NewProvider(flagd.WithFileResolver(), flagd.WithOfflineFilePath(path))
	if err != nil {
		t.Fatal(err)
	}
	domain := t.Name() + targeting
	if err := openfeature.SetNamedProviderAndWait(domain, provider); err != nil {
		t.Fatal(err)
	}
	return NewFlags(openfeature.NewClient(domain), true)
}

// onNew returns which of n users get the new engine.
func onNew(f *Flags, n int) map[string]bool {
	on := map[string]bool{}
	for i := range n {
		u := fmt.Sprintf("user-%05d", i)
		if f.Engine(context.Background(), Request{User: u, ID: "r"}) == New {
			on[u] = true
		}
	}
	return on
}

func TestShippedFileKeepsEveryoneOnTheOldEngine(t *testing.T) {
	f := load(t, "")
	if n := len(onNew(f, 100)); n != 0 {
		t.Errorf("new engine for %d users, want 0", n)
	}
	if !f.SearchEnabled(context.Background(), Request{User: "u"}) {
		t.Error("search is off in the shipped file")
	}
}

func TestGrowingThePercentageKeepsWhoWasIn(t *testing.T) {
	five := onNew(load(t, `{"fractional":[["on",5],["off",95]]}`), 2000)
	if len(five) == 0 {
		t.Fatal("nobody is in at 5 percent")
	}
	quarter := onNew(load(t, `{"fractional":[["on",25],["off",75]]}`), 2000)
	for u := range five {
		if !quarter[u] {
			t.Errorf("%s was in at 5 percent and is out at 25", u)
		}
	}
}

// Writing the variants in the other order moves the "on" range to the far end.
func TestSwappingTheOrderMovesEveryone(t *testing.T) {
	five := onNew(load(t, `{"fractional":[["on",5],["off",95]]}`), 2000)
	if len(five) == 0 {
		t.Fatal("nobody is in at 5 percent")
	}
	swapped := onNew(load(t, `{"fractional":[["off",75],["on",25]]}`), 2000)
	for u := range five {
		if swapped[u] {
			t.Errorf("%s stayed in after the order was swapped", u)
		}
	}
}

func TestTenantRule(t *testing.T) {
	f := load(t, `{"if":[{"==":[{"var":"tenant"},"acme"]},"on","off"]}`)
	if f.Engine(context.Background(), Request{User: "a", Tenant: "acme"}) != New {
		t.Error("acme should get the new engine")
	}
	if f.Engine(context.Background(), Request{User: "a", Tenant: "other"}) != Old {
		t.Error("another tenant should get the old engine")
	}
}

// emptyClient reads a flag file with no flags in it.
func emptyClient(t *testing.T) *openfeature.Client {
	t.Helper()
	provider, err := flagd.NewProvider(flagd.WithFileResolver(),
		flagd.WithOfflineFilePath(write(t, `{"flags":{}}`)))
	if err != nil {
		t.Fatal(err)
	}
	if err := openfeature.SetNamedProviderAndWait(t.Name(), provider); err != nil {
		t.Fatal(err)
	}
	return openfeature.NewClient(t.Name())
}

// The code's default is what a caller gets when a flag cannot be read.
func TestMissingFlagGivesTheDefaults(t *testing.T) {
	client := emptyClient(t)
	ctx, req := context.Background(), Request{User: "u"}
	if NewFlags(client, true).Engine(ctx, req) != Old {
		t.Error("missing rollout flag must mean the old engine")
	}
	if !NewFlags(client, true).SearchEnabled(ctx, req) || NewFlags(client, false).SearchEnabled(ctx, req) {
		t.Error("a missing kill switch must give the default passed in")
	}
}

func write(t *testing.T, content string) string {
	t.Helper()
	path := filepath.Join(t.TempDir(), "flags.json")
	if err := os.WriteFile(path, []byte(content), 0o600); err != nil {
		t.Fatal(err)
	}
	return path
}
