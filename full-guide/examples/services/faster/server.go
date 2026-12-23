package faster

import (
	"encoding/json"
	"errors"
	"net/http"
	"runtime/metrics"
	"strconv"
)

// Bucket spreads customers over 64 counters. It exists to be benchmarked.
func Bucket(customer uint64) uint64 {
	// The finalizer of splitmix64: a few instructions, no memory, no calls.
	x := customer + 0x9E3779B97F4A7C15
	x = (x ^ x>>30) * 0xBF58476D1CE4E5B9
	x = (x ^ x>>27) * 0x94D049BB133111EB
	return (x ^ x>>31) % 64
}

// SummaryHandler serves GET /summary?customer=N with the given implementation.
func SummaryHandler(s *Store, build func(int, []Order) ([]byte, error)) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		customer, err := strconv.Atoi(r.URL.Query().Get("customer"))
		if err != nil {
			http.Error(w, "customer must be a number", http.StatusBadRequest)
			return
		}
		body, err := build(customer, s.Orders(customer))
		if err != nil {
			http.Error(w, "internal error", http.StatusInternalServerError)
			return
		}
		w.Header().Set("Content-Type", "application/json")
		_, _ = w.Write(body)
	})
}

// ReserveHandler serves POST /reserve?title=N. The title wraps around the
// catalogue, so a load generator can send a plain sequence number.
func ReserveHandler(l *Ledger, titles int) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		n, err := strconv.Atoi(r.URL.Query().Get("title"))
		if err != nil || n < 0 {
			http.Error(w, "title must be a number", http.StatusBadRequest)
			return
		}
		left, err := l.Reserve(SKU(n%titles), 1)
		switch {
		case errors.Is(err, ErrSoldOut):
			http.Error(w, err.Error(), http.StatusConflict)
		case err != nil:
			http.Error(w, "reservation failed", http.StatusInternalServerError)
		default:
			_, _ = w.Write([]byte(strconv.Itoa(left) + "\n"))
		}
	})
}

// RuntimeStats reports what the garbage collector has cost since the start.
func RuntimeStats(w http.ResponseWriter, _ *http.Request) {
	samples := []metrics.Sample{
		{Name: "/gc/cycles/total:gc-cycles"},
		{Name: "/cpu/classes/gc/total:cpu-seconds"},
		{Name: "/cpu/classes/user:cpu-seconds"},
		{Name: "/gc/heap/allocs:bytes"},
		{Name: "/memory/classes/total:bytes"},
		{Name: "/memory/classes/heap/released:bytes"},
	}
	metrics.Read(samples)
	_ = json.NewEncoder(w).Encode(map[string]float64{
		"gc_cycles":   float64(samples[0].Value.Uint64()),
		"gc_cpu_s":    samples[1].Value.Float64(),
		"user_cpu_s":  samples[2].Value.Float64(),
		"alloc_bytes": float64(samples[3].Value.Uint64()),
		"memory_mib":  float64(samples[4].Value.Uint64()-samples[5].Value.Uint64()) / (1 << 20),
	})
}
