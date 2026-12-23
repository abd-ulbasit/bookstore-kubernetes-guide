package faster

import (
	"bytes"
	"flag"
	"testing"
)

// -impl picks the implementation, so before and after run under the same
// benchmark name from one test binary and can be interleaved for benchstat.
var impl = flag.String("impl", "structs", "summary implementation: maps, append or structs")

func summaryImpl(tb testing.TB) func(int, []Order) ([]byte, error) {
	switch *impl {
	case "maps":
		return SummaryMaps
	case "append":
		return SummaryStructsAppend
	case "structs":
		return SummaryStructs
	}
	tb.Fatalf("unknown -impl %q", *impl)
	return nil
}

func TestSummaryUnchanged(t *testing.T) {
	s := NewStore(3, 40)
	for _, customer := range []int{1, 3, 99} { // 99 has no orders
		a, errA := SummaryMaps(customer, s.Orders(customer))
		if errA != nil {
			t.Fatal(errA)
		}
		for name, build := range map[string]func(int, []Order) ([]byte, error){
			"append": SummaryStructsAppend, "structs": SummaryStructs,
		} {
			b, err := build(customer, s.Orders(customer))
			if err != nil {
				t.Fatal(err)
			}
			if !bytes.Equal(a, b) {
				t.Fatalf("customer %d: outputs differ\nmaps: %.200s\n%s: %.200s", customer, a, name, b)
			}
		}
	}
}

func BenchmarkSummary(b *testing.B) {
	orders := NewStore(1, 200).Orders(1)
	f := summaryImpl(b)
	b.ReportAllocs()
	for b.Loop() {
		if _, err := f(1, orders); err != nil {
			b.Fatal(err)
		}
	}
}
