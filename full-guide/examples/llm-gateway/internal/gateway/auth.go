package gateway

import (
	"crypto/sha256"
	"crypto/subtle"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"net/http"
	"strings"
)

// Keys maps the SHA-256 of an API key to its tenant. The gateway never holds a
// key at rest, so reading its Secret does not give anyone a working key. A
// plain hash is enough only because the keys are long random strings; a
// password would need a slow hash.
type Keys []struct {
	Tenant string `json:"tenant"`
	SHA256 string `json:"sha256"`
}

// ParseKeys reads the JSON list and rejects an entry that could never match.
func ParseKeys(data []byte) (Keys, error) {
	var k Keys
	if err := json.Unmarshal(data, &k); err != nil {
		return nil, fmt.Errorf("keys: %w", err)
	}
	for i, e := range k {
		b, err := hex.DecodeString(e.SHA256)
		if err != nil || len(b) != sha256.Size || e.Tenant == "" {
			return nil, fmt.Errorf("keys: bad entry for tenant %q", e.Tenant)
		}
		// Tenant compares lower-case hex, so store it that way.
		k[i].SHA256 = hex.EncodeToString(b)
	}
	return k, nil
}

// Tenant is the only source of the tenant's name. A header such as X-Tenant-ID
// is something the client typed, so nothing reads it.
func (k Keys) Tenant(r *http.Request) (string, bool) {
	key, ok := strings.CutPrefix(r.Header.Get("Authorization"), "Bearer ")
	if !ok {
		return "", false
	}
	sum := sha256.Sum256([]byte(key))
	got := []byte(hex.EncodeToString(sum[:]))
	tenant := ""
	// Compare against every entry, each in constant time, so that the time
	// taken says nothing about how close a guess was.
	for _, e := range k {
		if subtle.ConstantTimeCompare(got, []byte(e.SHA256)) == 1 {
			tenant = e.Tenant
		}
	}
	return tenant, tenant != ""
}
