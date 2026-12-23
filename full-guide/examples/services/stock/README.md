# stock: writes that stay correct

A small order service for [chapter 20.02][ch]. Books have a stock count, an
order takes from it, and every row belongs to a tenant.

| File | The one idea in it |
|---|---|
| `idempotency.go` | a key stored in the same transaction as the order |
| `stock.go` | four ways to take stock, one wrong one, and the lock order |
| `retry.go` | running a whole transaction again, with a limit and jitter |
| `store.go` | one transaction for one tenant |
| `orders.go` | the write and the list, in the order the steps must happen |
| `cursor.go` | an opaque page position, checked on the way in |
| `problem.go`, `server.go` | what each status tells a caller |
| `auth.go` | the tenant comes from a verified token |
| `cache.go` | the stale value a slow reader would store |
| `schema.sql`, `rls.sql`, `roles.sql` | constraints, row policies, two roles |
| `cmd/` | a proxy that loses answers, a load client with an audit, demos |
| `rebuild/` | the exercise at the end of the chapter |

`BREAK=name` (see `config.go`) removes one repair so that the same load or test
shows the fault. It is for the lab only. The tests need PostgreSQL; the lab
script `security-lab/labs/20-02.sh` runs them.

[ch]: ../../../20-services-behind-the-platform/02-writes-that-stay-correct.md
