// Package faster is a small service with two planted performance problems and
// the tools to prove that a change fixed them (chapter 20.05).
package faster

import "fmt"

// Line is one book in an order.
type Line struct {
	SKU   string
	Qty   int
	Cents int
}

// Order is one order of one customer.
type Order struct {
	ID    int
	Lines []Line
}

// Store keeps every order in memory. It is the service's live heap: the data
// the garbage collector has to walk on every cycle.
type Store struct {
	byCustomer map[int][]Order
}

// NewStore builds the same orders on every call: no random numbers, so two
// runs and two implementations work on identical input.
func NewStore(customers, ordersEach int) *Store {
	s := &Store{byCustomer: make(map[int][]Order, customers)}
	id := 0
	for c := 1; c <= customers; c++ {
		orders := make([]Order, ordersEach)
		for i := range orders {
			id++
			lines := make([]Line, 3)
			for j := range lines {
				lines[j] = Line{
					SKU:   fmt.Sprintf("book-%07d", (id*7+j)%100000),
					Qty:   1 + (id+j)%4,
					Cents: 500 + (id*13+j*101)%4000,
				}
			}
			orders[i] = Order{ID: id, Lines: lines}
		}
		s.byCustomer[c] = orders
	}
	return s
}

// Orders returns a customer's orders, or nil for an unknown customer.
func (s *Store) Orders(customer int) []Order { return s.byCustomer[customer] }
