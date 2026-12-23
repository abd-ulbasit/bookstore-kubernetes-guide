package main

import (
	"encoding/json"
	"net/http"
)

// problem is an error answer in the shape of RFC 9457. Retryable is this
// service's one extension field: may the caller send the same request, with the
// same Idempotency-Key, again?
type problem struct {
	Type      string `json:"type"`
	Title     string `json:"title"`
	Status    int    `json:"status"`
	Detail    string `json:"detail,omitempty"`
	Retryable bool   `json:"retryable"`
}

func (p *problem) Error() string { return p.Title }

const problemBase = "https://bookstore.example/problems/"

func newProblem(status int, kind, title, detail string, retryable bool) *problem {
	return &problem{Type: problemBase + kind, Title: title, Status: status, Detail: detail, Retryable: retryable}
}

// Every error text a caller can see is written here. None of it comes from a
// driver, a decoder or the database, which quote the values they were given.
var (
	errBadRequest  = newProblem(400, "bad-request", "The request is not valid", "Send one JSON object with the documented fields.", false)
	errNoKey       = newProblem(400, "key-required", "Idempotency-Key is required", "Send 1 to 128 visible characters, new for each new order.", false)
	errBadCursor   = newProblem(400, "bad-cursor", "The cursor is not valid", "Send next_cursor exactly as it was received.", false)
	errNoToken     = newProblem(401, "unauthorized", "A valid token is required", "", false)
	errNoBook      = newProblem(404, "not-found", "No such book", "", false)
	errOutOfStock  = newProblem(409, "out-of-stock", "Not enough copies", "Nothing was ordered.", false)
	errDuplicate   = newProblem(409, "already-exists", "It already exists", "", false)
	errKeyReused   = newProblem(422, "key-reused", "The key was used for a different request", "Use a new key for a new request.", false)
	errInternal    = newProblem(500, "internal", "Internal error", "The outcome is unknown. Retry with the same key.", true)
	errUnavailable = newProblem(503, "unavailable", "Busy, retry later", "The outcome may be unknown. Retry with the same key.", true)
)

func writeProblem(w http.ResponseWriter, p *problem) {
	if p.Status == http.StatusServiceUnavailable {
		w.Header().Set("Retry-After", "1")
	}
	w.Header().Set("Content-Type", "application/problem+json")
	w.WriteHeader(p.Status)
	_ = json.NewEncoder(w).Encode(p)
}
