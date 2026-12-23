package main

import (
	"context"
	"crypto/sha256"
	"encoding/json"
	"errors"
	"strings"

	"github.com/jackc/pgx/v5"
)

// parseKey accepts the header as a bare token or as the quoted string the IETF
// draft asks for.
func parseKey(v string) (string, bool) {
	if len(v) >= 2 && strings.HasPrefix(v, `"`) && strings.HasSuffix(v, `"`) {
		v = v[1 : len(v)-1]
	}
	if v == "" || len(v) > 128 {
		return "", false
	}
	for _, r := range v {
		if r < 0x21 || r > 0x7e || r == '"' || r == '\\' {
			return "", false
		}
	}
	return v, true
}

// fingerprint identifies who asked and what was asked for. It hashes the
// decoded request, so white space and field order do not make a retry look like
// a new request. The customer is part of it: keys belong to the tenant, and
// without it a second customer with the same key and body would be handed the
// first one's order.
func fingerprint(customer string, o orderRequest) []byte {
	b, _ := json.Marshal(struct {
		Customer string
		Order    orderRequest
	}{customer, o})
	sum := sha256.Sum256(b)
	return sum[:]
}

// claim takes the key for this transaction. done is the stored answer when the
// key was already used for the same request.
//
// ORDER MATTERS: claim is the first statement that writes. While this
// transaction is open, a second request with the same key waits inside its own
// INSERT. If this one commits, the second does nothing and reads the answer. If
// this one rolls back or the process dies, the second gets the key.
func claim(ctx context.Context, tx pgx.Tx, tenant, key string, hash []byte) (done string, err error) {
	tag, err := tx.Exec(ctx, `INSERT INTO idempotency_keys (tenant, key, body_hash)
		VALUES ($1, $2, $3) ON CONFLICT (tenant, key) DO NOTHING`, tenant, key, hash)
	if err != nil || tag.RowsAffected() == 1 {
		return "", err
	}
	return lookup(ctx, tx, tenant, key, hash)
}

// lookup returns the stored answer for a key, or "" when there is none.
func lookup(ctx context.Context, tx pgx.Tx, tenant, key string, hash []byte) (string, error) {
	var stored []byte
	var response string
	err := tx.QueryRow(ctx, `SELECT body_hash, response FROM idempotency_keys
		WHERE tenant = $1 AND key = $2`, tenant, key).Scan(&stored, &response)
	switch {
	case errors.Is(err, pgx.ErrNoRows):
		return "", nil
	case err != nil:
		return "", err
	case string(stored) != string(hash):
		return "", errKeyReused
	}
	return response, nil
}

// remember stores the answer next to the key, before the commit.
func remember(ctx context.Context, tx pgx.Tx, tenant, key, response string) error {
	_, err := tx.Exec(ctx, `UPDATE idempotency_keys SET response = $3 WHERE tenant = $1 AND key = $2`,
		tenant, key, response)
	return err
}
