package books

import (
	"context"
	"encoding/json"
	"fmt"
	"os"
	"testing"

	flagd "github.com/open-feature/go-sdk-contrib/providers/flagd/pkg"
	"github.com/open-feature/go-sdk/openfeature"
)

// The shipped file is evaluated as it is, by the same flagd evaluator. A rule
// that names a variant that does not exist gives reason ERROR, and in the
// service the caller would get the code's default. Every flag here is a
// boolean. Only these tenants and users are tried.
func TestShippedFlagsEvaluateWithoutError(t *testing.T) {
	raw, err := os.ReadFile("flags.json")
	if err != nil {
		t.Fatal(err)
	}
	var file struct {
		Flags map[string]json.RawMessage `json:"flags"`
	}
	if err := json.Unmarshal(raw, &file); err != nil {
		t.Fatal(err)
	}
	if len(file.Flags) == 0 {
		t.Fatal("no flags in the file")
	}
	provider, err := flagd.NewProvider(flagd.WithFileResolver(), flagd.WithOfflineFilePath("flags.json"))
	if err != nil {
		t.Fatal(err)
	}
	if err := openfeature.SetNamedProviderAndWait(t.Name(), provider); err != nil {
		t.Fatal(err)
	}
	client := openfeature.NewClient(t.Name())
	for key := range file.Flags {
		for _, tenant := range []string{"", "acme", "globex"} {
			for i := range 100 {
				r := Request{User: fmt.Sprintf("user-%05d", i), Tenant: tenant, ID: "r"}
				got, err := client.BooleanValueDetails(context.Background(), key, false, r.evaluation())
				if got.Reason == openfeature.ErrorReason {
					t.Errorf("%s, tenant %q, %s: %v", key, tenant, r.User, err)
					break
				}
			}
		}
	}
}
