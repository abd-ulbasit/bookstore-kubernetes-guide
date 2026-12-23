package faster

import "encoding/json"

// The fields are in alphabetical order of their JSON names, which is the order
// encoding/json writes map keys in. That keeps the bytes identical to
// SummaryMaps, and TestSummaryUnchanged holds it there.
type lineJSON struct {
	Cents int    `json:"cents"`
	Qty   int    `json:"qty"`
	SKU   string `json:"sku"`
}

type orderJSON struct {
	ID         int        `json:"id"`
	Lines      []lineJSON `json:"lines"`
	TotalCents int        `json:"total_cents"`
}

type summaryJSON struct {
	Customer   int         `json:"customer"`
	Orders     []orderJSON `json:"orders"`
	TotalCents int         `json:"total_cents"`
}

// SummaryStructs makes two changes to SummaryMaps: typed values in place of
// maps, and slices sized once, with one backing array for all the lines of a
// response.
func SummaryStructs(customer int, orders []Order) ([]byte, error) {
	n := 0
	for _, o := range orders {
		n += len(o.Lines)
	}
	all := make([]lineJSON, 0, n)
	res := summaryJSON{Customer: customer, Orders: make([]orderJSON, 0, len(orders))}
	for _, o := range orders {
		start, total := len(all), 0
		for _, l := range o.Lines {
			all = append(all, lineJSON{Cents: l.Cents, Qty: l.Qty, SKU: l.SKU})
			total += l.Qty * l.Cents
		}
		res.TotalCents += total
		res.Orders = append(res.Orders, orderJSON{ID: o.ID, Lines: all[start:len(all):len(all)], TotalCents: total})
	}
	return json.Marshal(res)
}
