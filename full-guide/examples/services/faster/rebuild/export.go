// Package rebuild is the exercise at the end of chapter 20.05: the nightly
// stock export is too slow. Find out why, change one thing, prove it.
package rebuild

import (
	"io"
	"strconv"
)

// Item is one row of the export.
type Item struct {
	SKU   string
	Stock int
}

// Export writes one CSV line per item to w.
func Export(w io.Writer, items []Item) error {
	for _, it := range items {
		for _, field := range []string{it.SKU, ",", strconv.Itoa(it.Stock), "\n"} {
			if _, err := io.WriteString(w, field); err != nil {
				return err
			}
		}
	}
	return nil
}
