package faster

import "encoding/json"

// SummaryMaps builds the response from maps. It is correct and easy to write.
// Every order and every line costs a map, and every number stored in a map[string]any
// is boxed: all of it is garbage as soon as the response is written.
func SummaryMaps(customer int, orders []Order) ([]byte, error) {
	out := []map[string]any{}
	grand := 0
	for _, o := range orders {
		lines := []map[string]any{}
		total := 0
		for _, l := range o.Lines {
			lines = append(lines, map[string]any{"sku": l.SKU, "qty": l.Qty, "cents": l.Cents})
			total += l.Qty * l.Cents
		}
		grand += total
		out = append(out, map[string]any{"id": o.ID, "lines": lines, "total_cents": total})
	}
	return json.Marshal(map[string]any{"customer": customer, "orders": out, "total_cents": grand})
}
