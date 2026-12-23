// Package quota counts API units for each tenant and refuses a request
// that would pass the plan's limit for the billing window.
//
// A window is one month long and starts on the day and time the tenant signed
// up, in UTC. Counts live in memory: a restart forgets them.
package quota

import (
	"errors"
	"fmt"
	"sync"
	"time"
)

// Units per window for each plan.
var plans = map[string]int{
	"free":       1_000,
	"team":       50_000,
	"enterprise": 1_000_000,
}

// Account is one tenant of the API.
type Account struct {
	Tenant   string
	Plan     string
	SignedUp time.Time
}

type bucket struct {
	tenant string
	start  time.Time
}

// Meter holds the counts. It is safe for concurrent use.
type Meter struct {
	mu       sync.Mutex
	accounts map[string]Account
	used     map[bucket]int
}

// ErrUnknownTenant is returned for a tenant with no account.
var ErrUnknownTenant = errors.New("quota: unknown tenant")

// NewMeter returns a meter for the given accounts.
func NewMeter(accounts ...Account) (*Meter, error) {
	m := &Meter{accounts: make(map[string]Account), used: make(map[bucket]int)}
	for _, a := range accounts {
		if _, ok := plans[a.Plan]; !ok {
			return nil, fmt.Errorf("quota: tenant %s: unknown plan %q", a.Tenant, a.Plan)
		}
		m.accounts[a.Tenant] = a
	}
	return m, nil
}

// Allow records units against the tenant's current window and reports whether
// they fit. A request that does not fit records nothing.
func (m *Meter) Allow(tenant string, units int, now time.Time) (bool, error) {
	if units < 0 {
		return false, fmt.Errorf("quota: tenant %s: negative units %d", tenant, units)
	}
	m.mu.Lock()
	defer m.mu.Unlock()
	a, ok := m.accounts[tenant]
	if !ok {
		return false, fmt.Errorf("%w: %s", ErrUnknownTenant, tenant)
	}
	start, _ := Window(a.SignedUp, now)
	k := bucket{tenant, start}
	if m.used[k]+units > plans[a.Plan] {
		return false, nil
	}
	m.used[k] += units
	return true, nil
}

// Usage is what a tenant sees on the usage page.
type Usage struct {
	Start     time.Time
	Used      int
	Remaining int
	Resets    time.Time
}

// Usage reports the window that contains now.
func (m *Meter) Usage(tenant string, now time.Time) (Usage, error) {
	m.mu.Lock()
	defer m.mu.Unlock()
	a, ok := m.accounts[tenant]
	if !ok {
		return Usage{}, fmt.Errorf("%w: %s", ErrUnknownTenant, tenant)
	}
	start, end := Window(a.SignedUp, now)
	used := m.used[bucket{tenant, start}]
	return Usage{Start: start, Used: used, Remaining: plans[a.Plan] - used, Resets: end}, nil
}
