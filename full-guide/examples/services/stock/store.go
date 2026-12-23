package main

import (
	"context"
	"fmt"
	"strconv"
	"time"

	"github.com/jackc/pgx/v5"
	"github.com/jackc/pgx/v5/pgxpool"
)

// openPool makes a bounded pool with a time limit on every statement. Chapter
// 20.01 explains both.
func openPool(ctx context.Context, cfg config) (*pgxpool.Pool, error) {
	pc, err := pgxpool.ParseConfig(cfg.DSN)
	if err != nil {
		return nil, err
	}
	pc.MaxConns = int32(cfg.PoolSize)
	pc.ConnConfig.RuntimeParams["statement_timeout"] = strconv.FormatInt(cfg.StatementTimeout.Milliseconds(), 10)
	return pgxpool.NewWithConfig(ctx, pc)
}

// inTx runs fn in one transaction that belongs to one tenant. Every query of
// the service goes through here, reads included.
func (s *server) inTx(ctx context.Context, tenant string, iso pgx.TxIsoLevel, fn func(pgx.Tx) error) error {
	tx, err := s.db.BeginTx(ctx, pgx.TxOptions{IsoLevel: iso})
	if err != nil {
		return fmt.Errorf("begin: %w", err)
	}
	// After a commit this does nothing. It must not use ctx: a request that
	// ran out of time still has to give its transaction back.
	// The limit of its own frees the handler if the connection has stalled.
	defer func() {
		rctx, cancel := context.WithTimeout(context.WithoutCancel(ctx), 2*time.Second)
		defer cancel()
		_ = tx.Rollback(rctx)
	}()

	// true = until the end of this transaction, so the next request that gets
	// this pooled connection does not inherit the tenant.
	local := !s.cfg.isBroken("session-tenant")
	if _, err := tx.Exec(ctx, `SELECT set_config('app.tenant', $1, $2)`, tenant, local); err != nil {
		return fmt.Errorf("set tenant: %w", err)
	}
	if err := fn(tx); err != nil {
		return err
	}
	return tx.Commit(ctx)
}
