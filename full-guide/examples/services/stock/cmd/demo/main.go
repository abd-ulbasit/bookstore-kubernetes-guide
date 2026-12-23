// Command demo runs fixed interleavings of two sessions and prints them.
//
//	demo isolation   what each level lets two transactions do
//	demo deadlock    two transactions that lock two rows in opposite order
//	demo strict      decode a list answer as a strict version 1 client would
package main

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"log"
	"os"
	"time"

	"github.com/jackc/pgx/v5"
	"github.com/jackc/pgx/v5/pgconn"
)

var ctx = context.Background()

func main() {
	if len(os.Args) != 2 {
		log.Fatal("usage: demo isolation|deadlock|strict")
	}
	switch os.Args[1] {
	case "isolation":
		changingRead()
		lostUpdate()
		writeSkew()
	case "deadlock":
		deadlock()
	case "strict":
		strict()
	default:
		log.Fatal("unknown demo")
	}
}

func connect() *pgx.Conn {
	c, err := pgx.Connect(ctx, os.Getenv("ADMIN_DSN"))
	if err != nil {
		log.Fatal("cannot reach the database")
	}
	return c
}

func exec(q interface {
	Exec(context.Context, string, ...any) (pgconn.CommandTag, error)
}, sql string) error {
	_, err := q.Exec(ctx, sql)
	return err
}

func must(err error) {
	if err != nil {
		log.Fatal(err)
	}
}

func setup(c *pgx.Conn) {
	must(exec(c, `CREATE SCHEMA IF NOT EXISTS demo`))
	must(exec(c, `DROP TABLE IF EXISTS demo.editions`))
	// The rule of the shop: at least one edition of a title stays on sale.
	must(exec(c, `CREATE TABLE demo.editions (name text PRIMARY KEY, stock int, on_sale bool)`))
	must(exec(c, `INSERT INTO demo.editions VALUES ('hardback', 10, true), ('paperback', 10, true)`))
}

func begin(c *pgx.Conn, iso pgx.TxIsoLevel) pgx.Tx {
	tx, err := c.BeginTx(ctx, pgx.TxOptions{IsoLevel: iso})
	must(err)
	return tx
}

func count(tx pgx.Tx, sql string) (n int) {
	must(tx.QueryRow(ctx, sql).Scan(&n))
	return n
}

// outcome names what a statement or commit did.
func outcome(err error) string {
	var pg *pgconn.PgError
	if errors.As(err, &pg) {
		return "ERROR " + pg.Code + ": " + pg.Message
	}
	if err != nil {
		return err.Error()
	}
	return "ok"
}

var levels = []pgx.TxIsoLevel{pgx.ReadCommitted, pgx.RepeatableRead, pgx.Serializable}

func changingRead() {
	a, b := connect(), connect()
	fmt.Println("== 1. one transaction reads the same row twice")
	const read = `SELECT stock FROM demo.editions WHERE name = 'hardback'`
	for _, iso := range levels {
		setup(a)
		t1 := begin(a, iso)
		first := count(t1, read)
		must(exec(b, `UPDATE demo.editions SET stock = 9 WHERE name = 'hardback'`))
		fmt.Printf("%-16s T1 reads %d, T2 commits 9, T1 reads %d\n", iso, first, count(t1, read))
		must(t1.Rollback(ctx))
	}
}

func lostUpdate() {
	a, b := connect(), connect()
	fmt.Println("== 2. two transactions read 10, each takes one and writes the result")
	const read = `SELECT stock FROM demo.editions WHERE name = 'hardback'`
	const write = `UPDATE demo.editions SET stock = %d WHERE name = 'hardback'`
	for _, iso := range levels {
		setup(a)
		t1, t2 := begin(a, iso), begin(b, iso)
		s1, s2 := count(t1, read), count(t2, read)
		must(exec(t1, fmt.Sprintf(write, s1-1)))
		must(t1.Commit(ctx))
		err := exec(t2, fmt.Sprintf(write, s2-1))
		if err == nil {
			err = t2.Commit(ctx)
		} else {
			must(t2.Rollback(ctx))
		}
		var left int
		must(a.QueryRow(ctx, read).Scan(&left))
		sales := 1
		if err == nil {
			sales = 2
		}
		fmt.Printf("%-16s T1 ok; T2 %s; sales committed %d, stock is %d\n", iso, outcome(err), sales, left)
	}
}

func writeSkew() {
	a, b := connect(), connect()
	fmt.Println("== 3. rule: one edition stays on sale. Each sees two on sale and withdraws the other one's row")
	const read = `SELECT count(*) FROM demo.editions WHERE on_sale`
	const write = `UPDATE demo.editions SET on_sale = false WHERE name = '%s'`
	for _, iso := range levels {
		setup(a)
		t1, t2 := begin(a, iso), begin(b, iso)
		n1, n2 := count(t1, read), count(t2, read)
		must(exec(t1, fmt.Sprintf(write, "hardback")))
		must(exec(t2, fmt.Sprintf(write, "paperback")))
		e1 := t1.Commit(ctx)
		e2 := t2.Commit(ctx)
		var left int
		must(a.QueryRow(ctx, read).Scan(&left))
		fmt.Printf("%-16s T1 saw %d, commit %s; T2 saw %d, commit %s; on sale now %d\n", iso, n1, outcome(e1), n2, outcome(e2), left)
	}
}

func deadlock() {
	a, b, watch := connect(), connect(), connect()
	setup(a)
	const lock = `UPDATE demo.editions SET stock = stock - 1 WHERE name = '%s'`
	t1, t2 := begin(a, pgx.ReadCommitted), begin(b, pgx.ReadCommitted)
	must(exec(t1, fmt.Sprintf(lock, "hardback")))
	fmt.Println("T1 updates hardback: ok")
	must(exec(t2, fmt.Sprintf(lock, "paperback")))
	fmt.Println("T2 updates paperback: ok")
	first := make(chan error)
	go func() { first <- exec(t1, fmt.Sprintf(lock, "paperback")) }()
	// Wait until the server says T1 is waiting for a lock. No guessed delay.
	for waiting := false; !waiting; time.Sleep(5 * time.Millisecond) {
		must(watch.QueryRow(ctx, `SELECT EXISTS (SELECT 1 FROM pg_stat_activity
			WHERE pid = $1 AND wait_event_type = 'Lock')`, a.PgConn().PID()).Scan(&waiting))
	}
	fmt.Println("T1 updates paperback: waiting for T2")
	// The server ends one of the two, and which one is not ours to choose.
	err2 := exec(t2, fmt.Sprintf(lock, "hardback"))
	err1 := <-first
	fmt.Println("T2 updates hardback:", outcome(err2))
	fmt.Println("T1 updates paperback:", outcome(err1))
	for _, err := range []error{err1, err2} {
		var pg *pgconn.PgError
		if errors.As(err, &pg) {
			fmt.Println("DETAIL:", pg.Detail)
		}
	}
	for name, t := range []pgx.Tx{t1, t2} {
		failed := []error{err1, err2}[name] != nil
		if failed {
			must(t.Rollback(ctx))
			fmt.Printf("T%d rolled back; a caller runs it again from the start\n", name+1)
		} else {
			fmt.Printf("T%d commit: %s\n", name+1, outcome(t.Commit(ctx)))
		}
	}
}

// strict is a client written against version 1 of the list answer that refuses
// any field it does not know.
func strict() {
	var p struct {
		Orders []struct {
			ID       int64     `json:"id"`
			Customer string    `json:"customer"`
			Created  time.Time `json:"created_at"`
		} `json:"orders"`
		Next string `json:"next_cursor"`
	}
	dec := json.NewDecoder(os.Stdin)
	dec.DisallowUnknownFields()
	if err := dec.Decode(&p); err != nil {
		fmt.Println("strict client:", err)
		os.Exit(1)
	}
	fmt.Println("strict client: ok, orders:", len(p.Orders))
}
