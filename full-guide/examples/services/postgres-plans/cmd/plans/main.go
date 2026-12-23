// Command plans measures the lab's two questions from the client side: what a
// deep page costs through pgx, and what a slow statement does to a pool.
//
//	PGPASSWORD=... plans -dsn postgres://app@host/db page
//	PGPASSWORD=... plans -dsn postgres://app@host/db pool
package main

import (
	"context"
	"flag"
	"fmt"
	"os"
	"time"

	plans "github.com/bookstore-platform/postgres-plans"
)

func main() {
	dsn := flag.String("dsn", "", "PostgreSQL URL; the password comes from PGPASSWORD")
	flag.Parse()
	var err error
	switch ctx := context.Background(); flag.Arg(0) {
	case "page":
		err = page(ctx, *dsn)
	case "pool":
		err = pool(ctx, *dsn)
	default:
		err = fmt.Errorf("usage: plans -dsn URL page|pool")
	}
	if err != nil {
		fmt.Fprintln(os.Stderr, err)
		os.Exit(1)
	}
}

// page times page 1, a deep page by offset, and the same deep page by cursor.
func page(ctx context.Context, dsn string) error {
	const limit, deep, cursor = 50, 1_900_000, "book-1900000"
	repo, err := plans.Open(ctx, dsn, 8)
	if err != nil {
		return err
	}
	defer repo.Close()
	for _, c := range []struct {
		name string
		list func() ([]plans.Book, error)
	}{
		{"page 1, OFFSET 0", func() ([]plans.Book, error) { return repo.ListOffset(ctx, limit, 0) }},
		{"deep page, OFFSET 1900000", func() ([]plans.Book, error) { return repo.ListOffset(ctx, limit, deep) }},
		{"deep page, cursor " + cursor, func() ([]plans.Book, error) { return repo.ListAfter(ctx, cursor, limit) }},
	} {
		var took []time.Duration
		var books []plans.Book
		for i := range 4 {
			start := time.Now()
			if books, err = c.list(); err != nil {
				return err
			}
			if i > 0 { // the first run warms the cache and prepares the statement
				took = append(took, time.Since(start))
			}
		}
		s := plans.Spread(took)
		fmt.Printf("%-34s first id %s  min %v  median %v  max %v\n", c.name, books[0].ID,
			s.Min.Round(10*time.Microsecond), s.Median.Round(10*time.Microsecond), s.Max.Round(10*time.Microsecond))
	}
	return nil
}

// pool runs the same lookups three ways: alone, sharing 8 connections with the
// slow statement, and with the slow statement held to a pool of its own.
func pool(ctx context.Context, dsn string) error {
	load := plans.Load{Duration: 10 * time.Second, Every: 20 * time.Millisecond,
		Deadline: 500 * time.Millisecond, ReportSeconds: 2, BookID: "book-0000001"}
	for _, phase := range []struct {
		name     string
		reports  int
		separate bool
	}{
		{"lookups alone", 0, false},
		{"slow statement shares the pool of 8", 16, false},
		{"slow statement has its own pool of 2", 16, true},
	} {
		lookups, err := plans.Open(ctx, dsn, 8)
		if err != nil {
			return err
		}
		reports := lookups
		if phase.separate {
			if reports, err = plans.Open(ctx, dsn, 2); err != nil {
				lookups.Close()
				return err
			}
		}
		load.Reports = phase.reports
		fmt.Printf("phase: %s\n", phase.name)
		r := load.Run(ctx, lookups, reports)
		fmt.Printf("  ok %d  failed %d  p50 %v  p99 %v  acquires that waited %d  acquires given up %d  most connections in use %d\n",
			r.OK, r.Failed, r.P50.Round(10*time.Microsecond), r.P99.Round(10*time.Microsecond),
			r.Waited, r.GaveUp, r.MostAcquiredSeen)
		if phase.separate {
			reports.Close()
		}
		lookups.Close()
	}
	return nil
}
