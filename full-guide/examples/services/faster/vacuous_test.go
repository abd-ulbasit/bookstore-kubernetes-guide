package faster

// Two benchmarks that measure nothing, kept beside the repaired ones so the
// difference can be run. Do not copy the ones named Empty or ErrorPath.

import (
	"fmt"
	"net/http"
	"net/http/httptest"
	"testing"
)

// The result is unused and the function is small enough to inline, so the
// compiler deletes the work. What is left is the loop counter.
func BenchmarkBucketEmpty(b *testing.B) {
	for i := 0; i < b.N; i++ {
		Bucket(uint64(i))
	}
}

// b.Loop keeps arguments and results alive.
func BenchmarkBucket(b *testing.B) {
	var i uint64
	for b.Loop() {
		Bucket(i)
		i++
	}
}

// The parameter is "customer", not "id". Every iteration times a 400 response,
// which costs the same whatever the customer has ordered.
func BenchmarkHandlerErrorPath(b *testing.B) {
	benchHandler(b, "/summary?id=1", false)
}

func BenchmarkHandler(b *testing.B) {
	benchHandler(b, "/summary?customer=1", true)
}

func benchHandler(b *testing.B, url string, check bool) {
	for _, n := range []int{10, 1000} {
		b.Run(fmt.Sprintf("orders=%d", n), func(b *testing.B) {
			h := SummaryHandler(NewStore(1, n), SummaryStructs)
			req := httptest.NewRequest(http.MethodGet, url, nil)
			b.ReportAllocs()
			for b.Loop() {
				rec := httptest.NewRecorder()
				h.ServeHTTP(rec, req)
				if check && rec.Code != http.StatusOK {
					b.Fatalf("status %d", rec.Code)
				}
			}
		})
	}
}
