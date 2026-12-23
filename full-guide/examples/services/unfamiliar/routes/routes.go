// Package routes builds the log-query selectors each tenant's dashboard is
// allowed to use. The gateway appends nothing of its own: what Build returns
// is what the tenant can read.
package routes

import (
	"fmt"
	"slices"
	"strings"
)

// Platform holds what every tenant's query must carry.
type Platform struct {
	Cluster string
	Region  string
	// DropDebug hides debug lines from tenants.
	DropDebug bool

	common []string
}

// New prepares the selectors shared by all tenants once, at start-up.
func New(cluster, region string, dropDebug bool) *Platform {
	p := &Platform{Cluster: cluster, Region: region, DropDebug: dropDebug}
	p.common = append(p.common, fmt.Sprintf("cluster=%q", cluster))
	p.common = append(p.common, fmt.Sprintf("region=%q", region))
	if dropDebug {
		p.common = append(p.common, `level!="debug"`)
	}
	return p
}

// Rule is the query restriction for one tenant.
type Rule struct {
	Tenant    string
	Selectors []string
}

// Query renders the rule in the form the log store accepts.
func (r Rule) Query() string {
	return "{" + strings.Join(r.Selectors, ",") + "}"
}

// Build returns one rule per tenant, in the order given. A tenant name that
// could close the quoted value and add a selector of its own is refused.
func (p *Platform) Build(tenants []string) ([]Rule, error) {
	rules := make([]Rule, 0, len(tenants))
	for i, t := range tenants {
		if t == "" || strings.ContainsAny(t, "\"\\{},=") {
			return nil, fmt.Errorf("tenant %d: bad name %q", i, t)
		}
		if slices.Contains(tenants[:i], t) {
			return nil, fmt.Errorf("tenant %q listed twice", t)
		}
		selectors := append(p.common, fmt.Sprintf("namespace=%q", t))
		rules = append(rules, Rule{Tenant: t, Selectors: selectors})
	}
	return rules, nil
}
