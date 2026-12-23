package faster

import "encoding/json"

// SummaryStructsAppend is the first of the two changes on its own: the types of
// SummaryStructs, with slices that still grow by append. It exists so that the
// two can be measured apart.
func SummaryStructsAppend(customer int, orders []Order) ([]byte, error) {
	res := summaryJSON{Customer: customer, Orders: []orderJSON{}}
	for _, o := range orders {
		lines := []lineJSON{}
		total := 0
		for _, l := range o.Lines {
			lines = append(lines, lineJSON{Cents: l.Cents, Qty: l.Qty, SKU: l.SKU})
			total += l.Qty * l.Cents
		}
		res.TotalCents += total
		res.Orders = append(res.Orders, orderJSON{ID: o.ID, Lines: lines, TotalCents: total})
	}
	return json.Marshal(res)
}
