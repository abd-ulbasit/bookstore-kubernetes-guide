# PostgreSQL for the person who writes the queries

> A query that was right when it was written can become next year's slow page.
> This chapter teaches the query writer to find the statement that costs the
> most, read its plan, and fix the query or the schema.

**Estimated time:** the recorded lab run took 456 seconds, plus reading

**Tier:** A (containers only, no cluster). Run it only against machines and
databases you own.

**Prerequisites:**

- [Part 00 ch.08][p00-08]: the threat words
- [Part 05 ch.02][p05-02]: the hardening fields and the `restricted` level
- [Part 01 ch.01][p01-01]: Pods, the unit those fields describe
- a local Docker engine and `openssl`

**You'll know after this:**

- read a plan from the inside out, comparing estimated rows with actual rows
- find the costliest statement by total time, not by its slowest call
- run EXPLAIN ANALYZE on a write so that the change is undone
- replace a deep OFFSET page with a cursor, and say what that gives up
- choose composite, partial and covering indexes, and count their write cost
- fix a wrong row estimate and find the session that holds back VACUUM
- tell a full connection pool from a busy database
- say which privileges a plan reader needs, and what statement text reveals

<!-- tags: postgresql, query-plans, explain, pg-stat-statements, pagination, indexes, vacuum, connection-pool, least-privilege, availability, devsecops -->

## Why this exists

Most slow pages start as a query that was right when it was written. The table
grew, an index stopped fitting, or a transaction was left open. Fixing it takes
a way to find the costly statement among many, a way to read what the database
did with it, and a rule for measuring without changing data by accident.

The same work has a security side. A plan reader should hold only the privilege
the job needs. Statement text can keep values that do not belong in a
statistics view. An unbounded statement or an open transaction can slow a
service until it stops answering, with no attacker involved.

This chapter owns reading a plan and fixing it. Failover, restore, upgrades and
the Pooler (steps 14 to 15c) are in [chapter 08.07][c0807]. Online schema
changes and lock handling are steps 5a to 5l of [chapter 15.07][c1507]. The
connection budget is step 8 of [chapter 10.05][c1005]. Isolation levels and
constraints belong to [chapter 20.02][c2002].

## Mental model

The planner guesses and the executor measures. EXPLAIN shows the guess as
`cost=` and `rows=`. ANALYZE runs the statement and adds `actual time=` and the
actual `rows=`. A large gap between the two row counts means that the planner
worked from a wrong picture of the data, or that a LIMIT stopped a node before
it finished.

A plan is a tree. Read it from the inside out: start at the deepest nodes and
work upward, asking at each one how many rows came in and how many went out.
`actual time` and `rows` are averages per loop, so multiply by `loops` to get a
total. A parent node's cost, time and buffer counts include its children
([using EXPLAIN][using]).

Statistics decide the guess. The planner works from sampled statistics, which
can lag behind a fast-changing table, and it assumes that conditions on
different columns are independent ([planner statistics][stats]). The usual fix
is a better index or better statistics, not a query written around the planner.

Work also needs a bound. A LIMIT caps the rows returned, not the rows the
server has to produce. A page with a large OFFSET does more work as the page
number grows.

A transaction that stays open can hold an old snapshot. VACUUM cannot remove a
row version that such a snapshot might still read, so the table keeps growing.

## Threats and controls

| Threat | Control this chapter teaches | Where it goes deeper |
|---|---|---|
| A plan reader holds more privilege than the job needs | A login role that is not a superuser, with `pg_read_all_stats` and SELECT on named tables | [Predefined roles][roles] |
| Statement text holds data that a statistics reader sees | Values sent as parameters, never pasted into SQL, comments or SET | [pg_stat_statements][pgss] |
| Deep pages or slow statements use up the database or the pool | Keyset paging, a deadline on each call, a separate pool for slow work, `statement_timeout` as a default | [Client settings][client] |
| EXPLAIN ANALYZE changes data | BEGIN and ROLLBACK around every write | [EXPLAIN][explain] |
| An open transaction bloats a hot table | Find the oldest `backend_xmin` or `backend_xid`; set an idle-in-transaction timeout | [Monitoring statistics][monitor] |

## Diagrams

Triage starts at the statistics view, moves to the plan of the costliest
statement, and ends with the same measurement repeated after a change.

```mermaid
flowchart TD
    A["pg_stat_statements: sort by total_exec_time"] --> B["Top statement: calls, mean, max"]
    B --> C["EXPLAIN it, read the plan inside out"]
    C --> D{"What does the plan show?"}
    D -->|"OFFSET produces rows it throws away"| E["Keyset cursor on a unique key"]
    D -->|"Scan reads far more than it returns"| F["Index that matches filter and sort"]
    D -->|"Estimate far from actual"| G["ANALYZE or extended statistics"]
    E --> H["Measure again on the same data"]
    F --> H
    G --> H
    H --> A
```

Two faults in this chapter do not show up as a bad plan: dead rows held by an
old transaction, and a full pool in the application. Steps 11 to 13 cover them.

## Hands-on: four slow queries and one full pool

The lab starts a database, breaks it in known ways and fixes each one. Read each
step and write your prediction before you look at its output in the chapter or
in the run, and keep a wrong one on the page.

```bash
# from the repository root; LAB_KEEP=1 keeps the database for "Rebuild it"
LAB_KEEP=1 bash full-guide/examples/security-lab/labs/20-03.sh
```

### Lab header

- **What ran:** PostgreSQL 16.16, the current minor of the major this guide
  uses, from the image pinned in the script as `postgres:16.16-alpine` by digest
  (`sha256:e7642ac3e515e24afb33f63eb6a21f3326e4c0ae6110129f5ef206ee48502c93`).
  The 16 branch is supported until 2028-11-09 ([versioning policy][ver]). The
  client is built with Go 1.26.12 and pgx 5.13.0 and runs in a distroless
  image. The recording used `gcr.io/distroless/cc-debian12:nonroot`, the
  Dockerfile now uses `cc-debian13:nonroot`, and the lab was
  [run again on it][rerun]. Another rerun drew no report query in step 6,
  which the weights allow in about one run in eight.
- **Where:** a GitHub-hosted runner with 4 vCPU and about 15 GiB of memory,
  Docker 29.4.2, in [run 51418891928][run]. The [transcript][transcript]
  header speaks of a kind cluster of 0 nodes: no cluster was used.
- **Memory:** the database container is capped at 1.5 GiB and the client at
  1 GiB. The database's cgroup peak was 1536 MiB, which is the cap, because
  page cache counts toward it. Go build memory was not measured.
- **Disk:** the script asks for about 5 GB. At the end the data volume was
  1.822 GB, the database 1017 MB, the PostgreSQL image 435 MB and the client
  image 89.5 MB. The script does not remove the PostgreSQL image or the build
  cache.
- **Local engine only.** The script refuses a remote Docker engine.
- **Throwaway settings.** `synchronous_commit` is off, so a crash can lose the
  last commits. `autovacuum_naptime` is 5 s where the default is 1min
  ([autovacuum settings][autovac]). Copy neither to a database you care about.
- **Timings** are from one machine. Compare before and after within the run.

What did not work the first time, in the [first run][first]:

- Ten thousand new rows per table made the nested loop of step 9 take 104 to
  108 s a run, so the load was cut to 2,000 rows per table.
- `n_live_tup` showed 200000 for a table of 100000 rows. The lab reads
  `reltuples` now.
- `VACUUM (VERBOSE)` also prints the TOAST table, so the lab keeps the first
  two matching lines.

### The helpers

The commands below use the lab script's shell functions. They are copied here
so that each command can be read. `spread` runs a query once to warm up, then
reports three timed runs.

```bash
DB=p20-03-db NET=p20-03-net VOL=p20-03-data IMG=p20-03-plans
as() { docker exec -i -u 70 "$DB" psql -X -q -U "$1" -d shop "${@:2}"; }
sql() { local role=$1; shift; printf '%s;\n' "$@" | as "$role" 2>&1; }
# plan SQL: the plan PostgreSQL ran, with actual rows and buffers.
plan() { sql app "EXPLAIN (ANALYZE, BUFFERS) $1"; }
# spread SQL: one warm-up run, then the execution time of three more.
spread() {
  local i t all=""
  for i in 0 1 2 3; do
    t=$(sql app "EXPLAIN (ANALYZE, TIMING OFF) $1" | sed -n 's/.*Execution Time: \([0-9.]*\) ms.*/\1/p')
    [ "$i" = 0 ] || all="$all $t"
  done
  # shellcheck disable=SC2086
  printf '%s\n' $all | sort -n | awk '{v[NR]=$1} END {printf "execution time, 3 runs: min %s ms, median %s ms, max %s ms\n", v[1], v[2], v[3]}'
}
# bench FILE ARGS...: pgbench in the container, running the script read from stdin.
bench() {
  local f=$1; shift
  docker exec -i -u 70 "$DB" sh -c "cat > /tmp/$f"
  docker exec -u 70 "$DB" pgbench -n -U postgres -f "/tmp/$f" "$@" shop 2>&1
}
client() {
  docker run --rm --network "$NET" --read-only --tmpfs /tmp --cap-drop ALL \
    --security-opt no-new-privileges --memory 1g -e PGPASSWORD \
    -e PLANS_TEST_DSN="postgres://app@$DB:5432/plans_test?sslmode=disable" "$IMG" "$@"
}
DSN="postgres://app@$DB:5432/shop?sslmode=disable&application_name=plans"
```

`plan` and `spread` run as `app`, the application's role. `sql` takes the role
as its first argument. The Go client runs in its own locked-down container,
and `DSN` is its connection string for the `shop` database.

### Step 1: a database in a locked-down container

The script starts the database with these flags. The network was created with
`--internal`, so it has no route out, and no port is published. The block is an
excerpt of the lab script, not meant to be run on its own.

```bash
docker run -d --name "$DB" --network "$NET" --user 70:70 --cap-drop ALL \
  --security-opt no-new-privileges --read-only --tmpfs /tmp --tmpfs /var/run/postgresql:uid=70,gid=70 \
  --memory 1536m --shm-size 256m -v "$VOL":/var/lib/postgresql/data \
  -e POSTGRES_PASSWORD -e POSTGRES_DB=shop "$PG" \
  -c shared_buffers=256MB -c effective_cache_size=1GB -c work_mem=4MB \
  -c random_page_cost=1.1 -c default_statistics_target=100 -c jit=off \
  -c max_parallel_workers_per_gather=0 -c max_wal_size=2GB -c autovacuum_naptime=5s \
  -c synchronous_commit=off -c track_io_timing=on \
  -c shared_preload_libraries=pg_stat_statements >/dev/null || fail "the database did not start"
```

- `--user 70:70` starts PostgreSQL as its unprivileged user, not as root.
- `--cap-drop ALL` removes every Linux capability.
- `--security-opt no-new-privileges` stops a process gaining privilege through
  a set-user-ID file.
- `--read-only` makes the image's filesystem unwritable. The two `--tmpfs`
  mounts and the data volume are the only writable paths.
- `--memory 1536m` bounds what the database can take from the host.

The same ideas as Kubernetes fields are in [chapter 05.02][p05-02]. Check the
version and the settings that the plans depend on.

```bash
sql postgres "SELECT version()"
sql postgres "SELECT name, setting, unit FROM pg_settings WHERE name IN ('shared_buffers','effective_cache_size','work_mem','random_page_cost','default_statistics_target','jit','max_parallel_workers_per_gather','autovacuum_naptime','synchronous_commit') ORDER BY name"
```

<!-- gate: output -->
```text
                                         version                                          
------------------------------------------------------------------------------------------
 PostgreSQL 16.16 on x86_64-pc-linux-musl, compiled by gcc (Alpine 15.2.0) 15.2.0, 64-bit
(1 row)
```

<!-- gate: output -->
```text
              name               | setting | unit 
---------------------------------+---------+------
 autovacuum_naptime              | 5       | s
 default_statistics_target       | 100     | 
 effective_cache_size            | 131072  | 8kB
 jit                             | off     | 
 max_parallel_workers_per_gather | 0       | 
 random_page_cost                | 1.1     | 
 shared_buffers                  | 32768   | 8kB
 synchronous_commit              | off     | 
 work_mem                        | 4096    | kB
(9 rows)
```

`random_page_cost` at 1.1 tells the planner that a random read costs little
more than a sequential one, which suits fast storage. A higher value can pick
different plans. `jit` is off, so no JIT compilation time is in the timings,
and parallel query is off, so each plan is one process.
`shared_preload_libraries` loads `pg_stat_statements` for step 4.

The data is generated inside the database by `seed.sql`, and `roles.sql`
creates two roles: `app`, which reads and writes the rows, and `plan_reader`.

```bash
sql app "SELECT relname, reltuples::bigint AS rows_estimate, pg_size_pretty(pg_total_relation_size(oid)) AS size FROM pg_class WHERE relname IN ('books','orders','inventory') ORDER BY relname" "SELECT pg_size_pretty(pg_database_size('shop')) AS database"
sql postgres "SELECT rolname, rolsuper, rolcanlogin FROM pg_roles WHERE rolname IN ('app','plan_reader') ORDER BY 1"
```

<!-- gate: output -->
```text
  relname  | rows_estimate |  size  
-----------+---------------+--------
 books     |       2000000 | 324 MB
 inventory |        100000 | 14 MB
 orders    |       5000049 | 590 MB
(3 rows)

 database 
----------
 935 MB
(1 row)

   rolname   | rolsuper | rolcanlogin 
-------------+----------+-------------
 app         | f        | t
 plan_reader | f        | t
(2 rows)
```

The row counts are `reltuples`, the planner's own estimate. Neither role is a
superuser.

### Step 2: read a plan from the inside out

The query joins three inventory rows to their books.

```bash
plan "SELECT b.title, i.qty FROM inventory i JOIN books b ON b.id = 'book-' || to_char(i.book_no, 'FM0000000') WHERE i.book_no <= 3"
```

<!-- gate: output -->
```text
 Nested Loop  (cost=0.72..10.50 rows=3 width=17) (actual time=0.266..0.274 rows=3 loops=1)
   Buffers: shared hit=11 read=4 written=4
# ...
   ->  Index Scan using inventory_pkey on inventory i  (cost=0.29..2.54 rows=3 width=8) (actual time=0.006..0.007 rows=3 loops=1)
         Index Cond: (book_no <= 3)
         Buffers: shared hit=3
   ->  Index Scan using books_pkey on books b  (cost=0.43..2.65 rows=1 width=26) (actual time=0.085..0.085 rows=1 loops=3)
         Index Cond: (id = ('book-'::text || to_char(i.book_no, 'FM0000000'::text)))
         Buffers: shared hit=8 read=4 written=4
# ...
 Execution Time: 0.316 ms
```

1. Start at a deepest node. The Index Scan on `inventory_pkey` returns
   `rows=3` against an estimate of `rows=3`, so the guess was right.
2. Read the inner side, the Index Scan on `books_pkey`. It shows `loops=3`: it
   ran once for each inventory row.
3. Multiply by the loops. Each run returned one row in 0.085 ms, so three rows
   in about 0.26 ms.
4. Read the top node last. Its `shared hit=11 read=4` is the sum of its
   children: `hit=3` from the outer scan, `hit=8 read=4` from the inner.

`hit` means the page was already in shared buffers. `read` means PostgreSQL had
to ask the operating system for it. PostgreSQL 16 prints buffers only when
asked with `BUFFERS`. PostgreSQL 18 includes them by default with ANALYZE and
prints fractional row counts ([release notes][pg18]).

### Step 3: EXPLAIN ANALYZE runs the statement

Plain EXPLAIN only plans. EXPLAIN ANALYZE executes, so a write is a real write.
This step is deliberate: an UPDATE with no rollback, on throwaway data.

```bash
sql app "SELECT total_cents FROM orders WHERE id = 1"
sql app "EXPLAIN (ANALYZE, COSTS OFF) UPDATE orders SET total_cents = total_cents + 500 WHERE id = 1"
sql app "SELECT total_cents FROM orders WHERE id = 1"
```

<!-- gate: output -->
```text
 total_cents 
# ...
         101
# ...
 Update on orders (actual time=0.092..0.093 rows=0 loops=1)
   ->  Index Scan using orders_pkey on orders (actual time=0.032..0.033 rows=1 loops=1)
         Index Cond: (id = 1)
 Planning Time: 0.303 ms
 Execution Time: 0.160 ms
# ...
 total_cents 
# ...
         601
```

The total moved from 101 to 601. Now the safe form, for an UPDATE and then for
an INSERT.

```bash
sql app "BEGIN" "EXPLAIN (ANALYZE, BUFFERS, COSTS OFF) UPDATE orders SET total_cents = total_cents + 500 WHERE id = 1" "ROLLBACK" "SELECT total_cents FROM orders WHERE id = 1"
sql postgres "SELECT last_value FROM orders_id_seq"
sql app "BEGIN" "EXPLAIN (ANALYZE, COSTS OFF) INSERT INTO orders (customer_id, status, created_at, total_cents, note) VALUES (1, 'paid', now(), 1, 'x')" "ROLLBACK"
sql postgres "SELECT last_value FROM orders_id_seq"
```

<!-- gate: output -->
```text
 Update on orders (actual time=0.059..0.060 rows=0 loops=1)
   Buffers: shared hit=9
   ->  Index Scan using orders_pkey on orders (actual time=0.033..0.033 rows=1 loops=1)
         Index Cond: (id = 1)
         Buffers: shared hit=7
# ...
 Execution Time: 0.133 ms
# ...
 total_cents 
# ...
         601
# ...
 last_value 
# ...
    5000000
# ...
 Insert on orders (actual time=0.214..0.215 rows=0 loops=1)
   ->  Result (actual time=0.058..0.058 rows=1 loops=1)
 Planning Time: 0.051 ms
 Execution Time: 0.245 ms
# ...
 last_value 
# ...
    5000001
```

The total still reads 601 after the rolled-back UPDATE. The sequence did not
roll back: `last_value` went from 5000000 to 5000001 across the rolled-back
INSERT, so the next real insert skips a number. A rolled-back run also takes
its row locks until the ROLLBACK, so keep such a transaction short on a busy
table.

### Step 4: find the costly statement by total time

The lab resets the statistics, then runs three statements together for 20
seconds with pgbench: a book by key very often, a customer's order count often
and a report rarely. `pg_stat_statements` records calls and timings for each.
It needs the preload from step 1, which takes a restart to add, and a `CREATE
EXTENSION` in the database ([pg_stat_statements][pgss]).

Predict which statement tops each list, then read it sorted two ways, first by
the slowest single call and then by total time.

```bash
sql plan_reader "SELECT calls, round(total_exec_time) AS total_ms, round(mean_exec_time::numeric, 2) AS mean_ms, round(max_exec_time) AS max_ms, left(query, 62) AS query FROM pg_stat_statements WHERE query LIKE 'SELECT%FROM %' ORDER BY max_exec_time DESC LIMIT 3"
sql plan_reader "SELECT calls, round(total_exec_time) AS total_ms, round(mean_exec_time::numeric, 2) AS mean_ms, round(max_exec_time) AS max_ms, left(query, 62) AS query FROM pg_stat_statements WHERE query LIKE 'SELECT%FROM %' ORDER BY total_exec_time DESC LIMIT 3"
```

<!-- gate: output -->
```text
 calls | total_ms | mean_ms | max_ms |                             query                              
-------+----------+---------+--------+----------------------------------------------------------------
     4 |    36968 | 9241.89 |  11508 | SELECT status, count(DISTINCT customer_id), sum(total_cents) F
   106 |    39181 |  369.63 |    561 | SELECT count(*) FROM orders WHERE customer_id = $1
  9954 |     3820 |    0.38 |    210 | SELECT title FROM books WHERE id = $1 || lpad($2::text, $3, $4
(3 rows)

 calls | total_ms | mean_ms | max_ms |                             query                              
-------+----------+---------+--------+----------------------------------------------------------------
   106 |    39181 |  369.63 |    561 | SELECT count(*) FROM orders WHERE customer_id = $1
     4 |    36968 | 9241.89 |  11508 | SELECT status, count(DISTINCT customer_id), sum(total_cents) F
  9954 |     3820 |    0.38 |    210 | SELECT title FROM books WHERE id = $1 || lpad($2::text, $3, $4
(3 rows)
```

- By `max_exec_time` the report comes first: 4 calls, the slowest 11508 ms.
- By `total_exec_time` the customer count comes first: 106 calls, 39181 ms in
  total against 36968 ms for the report.
- The book lookup is last in both, at 0.38 ms a call, but it ran 9954 times.

Start with total time, because that is what the database spent. The query text
shows `$1` and not the value. Step 14 shows where that stops being true.

The reader here is `plan_reader`. Only superusers and roles with the
privileges of `pg_read_all_stats` see the statement text of other users
([pg_stat_statements][pgss]).

### Step 5: case 1, deep paging

The catalog lists books in order of id, fifty at a time, and the page number
reaches the database as an OFFSET. The SQL is the `List` query of the
[bookstore catalog repository][repo]. It sorts on the primary key.

Predict how page 1 compares with OFFSET 1900000, in time and in buffers.

```bash
plan "SELECT id, title, author, isbn FROM books ORDER BY id LIMIT 50 OFFSET 0"
plan "SELECT id, title, author, isbn FROM books ORDER BY id LIMIT 50 OFFSET 1900000"
spread "SELECT id, title, author, isbn FROM books ORDER BY id LIMIT 50 OFFSET 0"
spread "SELECT id, title, author, isbn FROM books ORDER BY id LIMIT 50 OFFSET 1900000"
```

<!-- gate: output -->
```text
 Limit  (cost=0.43..1.90 rows=50 width=49) (actual time=0.029..0.036 rows=50 loops=1)
   Buffers: shared hit=4
# ...
   ->  Index Scan using books_pkey on books  (cost=0.43..58979.83 rows=2000000 width=49) (actual time=0.027..0.032 rows=50 loops=1)
         Buffers: shared hit=4
# ...
 Execution Time: 0.057 ms
# ...
 Limit  (cost=56030.86..56032.33 rows=50 width=49) (actual time=390.233..390.240 rows=50 loops=1)
   Buffers: shared hit=1778 read=24979 written=18784
# ...
   ->  Index Scan using books_pkey on books  (cost=0.43..58979.83 rows=2000000 width=49) (actual time=0.032..332.588 rows=1900050 loops=1)
         Buffers: shared hit=1778 read=24979 written=18784
# ...
 Execution Time: 390.275 ms
# ...
execution time, 3 runs: min 0.048 ms, median 0.050 ms, max 0.055 ms
execution time, 3 runs: min 102.992 ms, median 103.478 ms, max 105.120 ms
```

Page 1 takes 0.050 ms at the median and the deep page 103.478 ms, about 2000
times as long. The deep plan's Index Scan shows `rows=1900050`: the server
produces 1,900,050 rows, discards 1,900,000 and returns 50. The Limit node
says `rows=50` and hides that. Rows skipped by OFFSET are still computed
([LIMIT and OFFSET][limit]).

The single `plan` run of the deep page took 390.275 ms, and it read 24979
pages from outside shared buffers. `spread` comes after a warm-up and leaves
out per-node timing, so compare its figures with each other.

**The fix: a keyset cursor.** Ask for the rows after the last key the user saw.
`id` is unique, so the order is stable, and the index goes straight there.
Predict the buffers.

```bash
plan "SELECT id, title, author, isbn FROM books WHERE id > 'book-1900000' ORDER BY id LIMIT 50"
spread "SELECT id, title, author, isbn FROM books WHERE id > 'book-1900000' ORDER BY id LIMIT 50"
```

<!-- gate: output -->
```text
 Limit  (cost=0.43..2.03 rows=50 width=49) (actual time=0.030..0.037 rows=50 loops=1)
   Buffers: shared hit=4
   ->  Index Scan using books_pkey on books  (cost=0.43..2579.50 rows=80564 width=49) (actual time=0.029..0.032 rows=50 loops=1)
         Index Cond: (id > 'book-1900000'::text)
         Buffers: shared hit=4
# ...
 Execution Time: 0.058 ms
# ...
execution time, 3 runs: min 0.054 ms, median 0.055 ms, max 0.061 ms
```

The cursor touches 4 buffers and its median is 0.055 ms. It gives up two
things:

- It cannot jump to page N. The client needs the last key of the page before.
- It needs a unique sort key. With repeated values a page can skip or repeat
  rows, and LIMIT over a non-unique order has no fixed result
  ([LIMIT][limit]).

**Through pgx.** The lab also measures from a Go program ([repo.go][service]),
built with the race detector and tested first.

```bash
client plans.test -test.v 2>&1 | grep -E '^(=== RUN|--- |    ---|PASS|FAIL|ok)|_test.go' | grep -v '^=== RUN'
client plans -dsn "$DSN" page
```

<!-- gate: output -->
```text
--- PASS: TestSpread (0.00s)
--- PASS: TestQuantile (0.00s)
--- PASS: TestKeysetReturnsTheSamePageAsOffset (0.03s)
--- PASS: TestDeleteBetweenPages (0.02s)
--- PASS: TestBusyPoolFailsAFastQuery (0.12s)
--- PASS: TestLoadSeparatePoolKeepsLookupsAlive (2.05s)
PASS
page 1, OFFSET 0                   first id book-0000001  min 300µs  median 310µs  max 340µs
deep page, OFFSET 1900000          first id book-1900001  min 88.39ms  median 88.41ms  max 89.94ms
deep page, cursor book-1900000     first id book-1900001  min 340µs  median 380µs  max 390µs
```

The medians are 310 µs for page 1, 88.41 ms for the deep OFFSET page and
380 µs for the cursor. `TestKeysetReturnsTheSamePageAsOffset` checks that both
forms return the same page. `TestDeleteBetweenPages` deletes a row on page 1
between two requests: OFFSET then skips `b011`, and the cursor does not.

### Step 6: case 2, a filter and a sort

This page shows a customer's latest paid orders: filter on two columns, sort on
a third, keep 20 rows. No index fits it. Predict the node types.

```bash
LATEST="SELECT id, created_at, total_cents FROM orders WHERE customer_id = 1234 AND status = 'paid' ORDER BY created_at DESC LIMIT 20"
```

```bash
plan "$LATEST"
spread "$LATEST"
```

<!-- gate: output -->
```text
 Limit  (cost=136731.04..136731.09 rows=20 width=20) (actual time=252.280..252.283 rows=20 loops=1)
   Buffers: shared hit=3961 read=57771
# ...
   ->  Sort  (cost=136731.04..136731.16 rows=49 width=20) (actual time=252.277..252.279 rows=20 loops=1)
         Sort Key: created_at DESC
         Sort Method: top-N heapsort  Memory: 27kB
         Buffers: shared hit=3961 read=57771
# ...
         ->  Seq Scan on orders  (cost=0.00..136729.73 rows=49 width=20) (actual time=1.134..252.203 rows=47 loops=1)
               Filter: ((customer_id = 1234) AND (status = 'paid'::text))
               Rows Removed by Filter: 4999953
               Buffers: shared hit=3958 read=57771
# ...
 Execution Time: 252.338 ms
# ...
execution time, 3 runs: min 244.184 ms, median 245.689 ms, max 249.810 ms
```

The sequential scan reads every row, keeps 47 and removes 4999953, and a top-N
sort picks 20. The median is 245.689 ms. The sort is cheap. The scan is the
cost.

First try an index that starts with the sort column. Predict whether the plan
improves, and by how much.

```bash
sql postgres "CREATE INDEX orders_created_customer ON orders (created_at, customer_id)"
plan "$LATEST"
spread "$LATEST"
```

<!-- gate: output -->
```text
 Limit  (cost=0.43..23950.27 rows=20 width=20) (actual time=3.364..42.641 rows=20 loops=1)
   Buffers: shared hit=21 read=8595 written=23
# ...
   ->  Index Scan Backward using orders_created_customer on orders  (cost=0.43..58677.53 rows=49 width=20) (actual time=3.362..42.627 rows=20 loops=1)
         Index Cond: (customer_id = 1234)
         Filter: (status = 'paid'::text)
         Buffers: shared hit=21 read=8595 written=23
# ...
 Execution Time: 42.673 ms
# ...
execution time, 3 runs: min 20.099 ms, median 22.348 ms, max 22.679 ms
```

The median fell to 22.348 ms, and that is still poor. The scan walks the index
in `created_at` order and checks `customer_id` inside the index as it goes. It
cannot jump to the customer's entries, because `customer_id` is not the leading
column. `status` is not in the index at all, so it is checked on the row. The
plan reads 8595 buffers from outside shared buffers to return 20 rows.

Put the equality columns first, then the sort column.

```bash
sql postgres "DROP INDEX orders_created_customer" "CREATE INDEX orders_customer_status_created ON orders (customer_id, status, created_at DESC)"
plan "$LATEST"
spread "$LATEST"
```

<!-- gate: output -->
```text
 Limit  (cost=0.43..23.28 rows=20 width=20) (actual time=0.030..0.102 rows=20 loops=1)
   Buffers: shared hit=20 read=3
# ...
   ->  Index Scan using orders_customer_status_created on orders  (cost=0.43..56.41 rows=49 width=20) (actual time=0.028..0.099 rows=20 loops=1)
         Index Cond: ((customer_id = 1234) AND (status = 'paid'::text))
         Buffers: shared hit=20 read=3
# ...
 Execution Time: 0.122 ms
# ...
execution time, 3 runs: min 0.098 ms, median 0.102 ms, max 0.103 ms
```

There is no Sort node. Both conditions are in the Index Cond, the entries are
already in `created_at` order, and the scan stops after 20 rows. It touches 23
buffers, and the median is 0.102 ms.

### Step 7: partial and covering indexes

The pending orders are 1 percent of the table, and a queue page sorts them by
time.

```bash
PENDING="SELECT id, customer_id, created_at FROM orders WHERE status = 'pending' ORDER BY created_at LIMIT 50"
```

Predict the size of a partial index against a full one on `(status,
created_at)`, which the lab builds only to compare and then drops.

```bash
plan "$PENDING"
spread "$PENDING"
sql postgres "CREATE INDEX orders_pending_created ON orders (created_at) WHERE status = 'pending'" "CREATE INDEX orders_status_created ON orders (status, created_at)"
sql postgres "SELECT indexrelname, pg_size_pretty(pg_relation_size(indexrelid)) AS size FROM pg_stat_user_indexes WHERE relname = 'orders' ORDER BY pg_relation_size(indexrelid) DESC"
sql postgres "DROP INDEX orders_status_created"
plan "$PENDING"
spread "$PENDING"
```

<!-- gate: output -->
```text
 Limit  (cost=101086.23..101086.35 rows=50 width=20) (actual time=317.341..317.347 rows=50 loops=1)
   Buffers: shared hit=50 read=74586 written=17
# ...
   ->  Sort  (cost=101086.23..101200.40 rows=45667 width=20) (actual time=317.339..317.341 rows=50 loops=1)
         Sort Key: created_at
         Sort Method: top-N heapsort  Memory: 28kB
         Buffers: shared hit=50 read=74586 written=17
# ...
         ->  Bitmap Heap Scan on orders  (cost=64777.55..99569.20 rows=45667 width=20) (actual time=154.052..312.720 rows=50000 loops=1)
               Recheck Cond: (status = 'pending'::text)
               Heap Blocks: exact=50000
               Buffers: shared hit=47 read=74586 written=17
# ...
               ->  Bitmap Index Scan on orders_customer_status_created  (cost=0.00..64766.13 rows=45667 width=0) (actual time=147.664..147.665 rows=50000 loops=1)
                     Index Cond: (status = 'pending'::text)
                     Buffers: shared hit=2 read=24631
# ...
 Execution Time: 317.577 ms
# ...
execution time, 3 runs: min 297.220 ms, median 299.436 ms, max 300.703 ms
          indexrelname          |  size   
--------------------------------+---------
 orders_customer_status_created | 194 MB
 orders_status_created          | 153 MB
 orders_pkey                    | 107 MB
 orders_pending_created         | 1112 kB
# ...
 Limit  (cost=0.29..1.81 rows=50 width=20) (actual time=0.235..0.444 rows=50 loops=1)
   Buffers: shared read=52
# ...
   ->  Index Scan using orders_pending_created on orders  (cost=0.29..1389.09 rows=45667 width=20) (actual time=0.234..0.433 rows=50 loops=1)
         Buffers: shared read=52
# ...
 Execution Time: 0.466 ms
# ...
execution time, 3 runs: min 0.073 ms, median 0.080 ms, max 0.086 ms
```

Before the new index, the planner used the step 6 index with `status` as its
second column, read 50000 rows from the table and sorted them: 299.436 ms at
the median. The partial index is 1112 kB and the full one 153 MB. With the
partial index the scan stops after 50 rows, at 0.080 ms.

A partial index is used only when the query's WHERE implies the index's
condition. PostgreSQL recognizes simple inequality implications. Otherwise the
condition has to match part of the WHERE clause. The match is made at planning
time. A prepared statement with `status = $1`, which is what pgx sends, cannot
use this index once PostgreSQL switches to a generic plan. Write
`status = 'pending'` in the SQL text ([partial indexes][partial]).

A covering index holds every column that a query reads. Predict the node type
for a total over customer 42's orders, before and after `INCLUDE`.

```bash
TOTAL="SELECT count(*), sum(total_cents) FROM orders WHERE customer_id = 42"
```

```bash
plan "$TOTAL"
spread "$TOTAL"
sql postgres "CREATE INDEX orders_customer_total ON orders (customer_id) INCLUDE (total_cents)" "VACUUM orders"
plan "$TOTAL"
spread "$TOTAL"
```

<!-- gate: output -->
```text
 Aggregate  (cost=57966.13..57966.14 rows=1 width=16) (actual time=235.574..235.576 rows=1 loops=1)
   Buffers: shared hit=178 read=62045
# ...
   ->  Bitmap Heap Scan on orders  (cost=1294.53..57476.13 rows=98000 width=4) (actual time=20.660..229.754 rows=100060 loops=1)
         Recheck Cond: (customer_id = 42)
         Heap Blocks: exact=61728
         Buffers: shared hit=178 read=62045
# ...
         ->  Bitmap Index Scan on orders_customer_status_created  (cost=0.00..1270.03 rows=98000 width=0) (actual time=12.093..12.094 rows=100060 loops=1)
               Index Cond: (customer_id = 42)
               Buffers: shared read=495
# ...
 Execution Time: 236.028 ms
# ...
execution time, 3 runs: min 230.956 ms, median 234.891 ms, max 239.779 ms
# ...
 Aggregate  (cost=2504.63..2504.64 rows=1 width=16) (actual time=11.973..11.974 rows=1 loops=1)
   Buffers: shared hit=3 read=277 written=208
# ...
   ->  Index Only Scan using orders_customer_total on orders  (cost=0.43..2014.63 rows=98000 width=4) (actual time=0.048..7.827 rows=100060 loops=1)
         Index Cond: (customer_id = 42)
         Heap Fetches: 4
         Buffers: shared hit=3 read=277 written=208
# ...
 Execution Time: 12.060 ms
# ...
execution time, 3 runs: min 5.821 ms, median 5.890 ms, max 5.890 ms
```

The first plan finds the rows through an index, then visits 61728 table pages to
fetch `total_cents`. With the column included, the plan is an
Index Only Scan with `Heap Fetches: 4`, and the median falls from 234.891 ms
to 5.890 ms. An index-only scan can skip the table only for pages that the
visibility map marks all-visible ([index-only scans][ios]).

### Step 8: what the indexes cost on write

Predict what an UPDATE of customer 42 does to that Index Only Scan. The lab
turns autovacuum off on `orders` to hold the effect still.

```bash
sql postgres "ALTER TABLE orders SET (autovacuum_enabled = false)"
sql app "UPDATE orders SET note = note || ' (seen)' WHERE customer_id = 42"
plan "$TOTAL"
sql postgres "VACUUM orders"
plan "$TOTAL"
sql postgres "ALTER TABLE orders RESET (autovacuum_enabled)"
```

<!-- gate: output -->
```text
 Aggregate  (cost=3856.86..3856.87 rows=1 width=16) (actual time=2620.222..2620.223 rows=1 loops=1)
   Buffers: shared hit=272 read=63326 dirtied=63114 written=62553
   I/O Timings: shared read=75.929 write=155.110
   ->  Index Only Scan using orders_customer_total on orders  (cost=0.43..3356.27 rows=100118 width=4) (actual time=0.047..2616.027 rows=100060 loops=1)
         Index Cond: (customer_id = 42)
         Heap Fetches: 200119
         Buffers: shared hit=272 read=63326 dirtied=63114 written=62553
         I/O Timings: shared read=75.929 write=155.110
# ...
 Execution Time: 2620.292 ms
# ...
 Aggregate  (cost=2507.93..2507.94 rows=1 width=16) (actual time=11.265..11.266 rows=1 loops=1)
   Buffers: shared hit=264
# ...
   ->  Index Only Scan using orders_customer_total on orders  (cost=0.43..2017.93 rows=98000 width=4) (actual time=0.027..7.146 rows=100060 loops=1)
         Index Cond: (customer_id = 42)
         Heap Fetches: 0
         Buffers: shared hit=264
# ...
 Execution Time: 11.329 ms
```

Right after the update the scan made 200119 heap fetches, because the changed
pages were no longer marked all-visible. After VACUUM it made 0. The 2620 ms
of the first plan is one run that also dirtied and wrote over 60000 pages, so
read the heap fetches and not the clock.

Writes pay too. The lab makes two copies of a million orders: `orders_plain`
has the primary key, and `orders_indexed` adds the three indexes built above.
Each run is 40000 transactions, measured in bytes of write-ahead log (WAL) per
transaction. Predict the ratio for an INSERT and for an UPDATE.

```bash
# write_cost TABLE STATEMENT [between]: WAL and full-page images per transaction
# over 40000 transactions, three runs. Each run starts right after a CHECKPOINT.
# With "between": one CHECKPOINT, one run that is not counted, then three runs
# with no CHECKPOINT of their own.
write_cost() {
  local table=$1 stmt=$2 mode=${3:-} i before images wal fpi tps
  local load='\\set c random(1, 100000)\n\\set n random(1, 1000000)\n%s;\n'
  if [ "$mode" = between ]; then
    sql postgres "CHECKPOINT" >/dev/null
    printf "$load" "${stmt//TABLE/$table}" | bench write.sql -c 4 -j 2 -t 10000 >/dev/null
  fi
  for i in 1 2 3; do
    [ "$mode" = between ] || sql postgres "CHECKPOINT" >/dev/null
    sleep 1 # the last run's backends report their counters as they exit
    before=$(printf 'SELECT pg_current_wal_insert_lsn();\n' | as postgres -At)
    images=$(printf 'SELECT wal_fpi FROM pg_stat_wal;\n' | as postgres -At)
    tps=$(printf "$load" "${stmt//TABLE/$table}" |
      bench write.sql -c 4 -j 2 -t 10000 | sed -n 's/^tps = \([0-9]*\).*/\1/p')
    sleep 1
    wal=$(printf "SELECT round(pg_wal_lsn_diff(pg_current_wal_insert_lsn(), '%s') / 40000);\n" "$before" | as postgres -At)
    fpi=$(printf 'SELECT wal_fpi - %s FROM pg_stat_wal;\n' "$images" | as postgres -At)
    echo "$table run $i: $wal bytes of WAL per transaction, $fpi full-page images, $tps tps"
  done
}
```

```bash
INSERT="INSERT INTO TABLE (customer_id, status, created_at, total_cents, note) VALUES (:c, 'pending', now(), 100, 'load')"
UPDATE="UPDATE TABLE SET status = 'paid', total_cents = total_cents + 1 WHERE id = :n"
```

```bash
write_cost orders_plain "$INSERT"
write_cost orders_indexed "$INSERT"
write_cost orders_plain "$UPDATE"
write_cost orders_indexed "$UPDATE"
sql postgres "SELECT relname, n_tup_upd AS updates, n_tup_hot_upd AS hot_updates, pg_size_pretty(pg_indexes_size(relid)) AS indexes FROM pg_stat_user_tables WHERE relname LIKE 'orders\_%' ORDER BY 1"
```

<!-- gate: output -->
```text
orders_plain run 1: 206 bytes of WAL per transaction, 3 full-page images, 16724 tps
orders_plain run 2: 206 bytes of WAL per transaction, 3 full-page images, 16573 tps
orders_plain run 3: 206 bytes of WAL per transaction, 4 full-page images, 16557 tps
orders_indexed run 1: 1810 bytes of WAL per transaction, 7514 full-page images, 16072 tps
orders_indexed run 2: 1919 bytes of WAL per transaction, 7554 full-page images, 16110 tps
orders_indexed run 3: 2321 bytes of WAL per transaction, 8060 full-page images, 15797 tps
orders_plain run 1: 3143 bytes of WAL per transaction, 14590 full-page images, 15474 tps
orders_plain run 2: 2692 bytes of WAL per transaction, 12479 full-page images, 16034 tps
orders_plain run 3: 2679 bytes of WAL per transaction, 12396 full-page images, 16186 tps
orders_indexed run 1: 5066 bytes of WAL per transaction, 27351 full-page images, 13743 tps
orders_indexed run 2: 5030 bytes of WAL per transaction, 29296 full-page images, 15295 tps
orders_indexed run 3: 5073 bytes of WAL per transaction, 29663 full-page images, 15382 tps
    relname     | updates | hot_updates | indexes 
----------------+---------+-------------+---------
 orders_indexed |  120000 |           0 | 146 MB
 orders_plain   |  120000 |      107066 | 24 MB
(2 rows)
```

The same four again, between checkpoints:

```bash
write_cost orders_plain "$INSERT" between
write_cost orders_indexed "$INSERT" between
write_cost orders_plain "$UPDATE" between
write_cost orders_indexed "$UPDATE" between
```

<!-- gate: output -->
```text
orders_plain run 1: 206 bytes of WAL per transaction, 1 full-page images, 16428 tps
orders_plain run 2: 206 bytes of WAL per transaction, 0 full-page images, 16653 tps
orders_plain run 3: 206 bytes of WAL per transaction, 0 full-page images, 16504 tps
orders_indexed run 1: 435 bytes of WAL per transaction, 158 full-page images, 16071 tps
orders_indexed run 2: 417 bytes of WAL per transaction, 1 full-page images, 16054 tps
orders_indexed run 3: 417 bytes of WAL per transaction, 0 full-page images, 16114 tps
orders_plain run 1: 499 bytes of WAL per transaction, 1585 full-page images, 15948 tps
orders_plain run 2: 229 bytes of WAL per transaction, 191 full-page images, 16123 tps
orders_plain run 3: 191 bytes of WAL per transaction, 19 full-page images, 16163 tps
orders_indexed run 1: 519 bytes of WAL per transaction, 626 full-page images, 15506 tps
orders_indexed run 2: 408 bytes of WAL per transaction, 20 full-page images, 15458 tps
orders_indexed run 3: 402 bytes of WAL per transaction, 4 full-page images, 15397 tps
```

| WAL bytes per transaction | `orders_plain` | `orders_indexed` |
|---|---|---|
| INSERT, right after a checkpoint | 206 | 1810 to 2321 |
| UPDATE, right after a checkpoint | 2679 to 3143 | 5030 to 5073 |
| INSERT, between checkpoints | 206 | 417 to 435 |
| UPDATE, between checkpoints | 191 to 499 | 402 to 519 |

The first series starts each run right after a CHECKPOINT. The first change to
a page after a checkpoint writes the whole page to WAL
([full_page_writes][fpw]), and the full-page image counts show how many there
were. Between checkpoints most pages have been written that way already, so
the figures are smaller and the gap narrows: the indexed INSERT costs about
twice the plain one, not nine to eleven times. The plain UPDATE was still
falling at the third run, as fewer pages were left to image.

The rate figures move from run to run, so treat the WAL figures as the result.
In the first series the plain table made 107066 of its 120000 updates as
heap-only tuple (HOT) updates, and the indexed table made none. A HOT update
puts the new version on the same page and adds no index entries. It needs free
room on the page and no change to a column that an index refers to
([HOT][hot]). The update changes `status` and `total_cents`, and the added
indexes refer to both. The indexes also take space: 146 MB against 24 MB.
Autovacuum is off on the two copies, so that only the statements write WAL.

A plain `CREATE INDEX`, as this lab uses, blocks writes to the table while it
builds. On a live table use `CREATE INDEX CONCURRENTLY`, which [chapter
15.07, steps 5d and 5e][c1507c] runs.

### Step 9: case 3, statistics after a bulk load

The lab loads `shipments` and `scans` with 300000 rows each and analyzes them.
It then adds 2000 rows of batch 31 to each and does not analyze. Autovacuum is
off on these two tables only, to hold that moment. Predict how many rows the
planner expects from batch 31, and which join it picks.

```bash
JOIN="SELECT count(*) FROM shipments s JOIN scans c ON c.order_no = s.order_no WHERE s.batch = 31 AND c.batch = 31"
```

```bash
plan "$JOIN"
spread "$JOIN"
sql postgres "ANALYZE shipments, scans"
plan "$JOIN"
spread "$JOIN"
```

<!-- gate: output -->
```text
 Aggregate  (cost=10224.84..10224.85 rows=1 width=8) (actual time=16669.364..16669.366 rows=1 loops=1)
   Buffers: shared hit=2675337
   ->  Nested Loop  (cost=0.00..10224.84 rows=1 width=0) (actual time=23.494..16668.227 rows=2000 loops=1)
         Join Filter: (s.order_no = c.order_no)
         Rows Removed by Join Filter: 3998000
         Buffers: shared hit=2675337
         ->  Seq Scan on shipments s  (cost=0.00..5112.41 rows=1 width=4) (actual time=11.825..12.431 rows=2000 loops=1)
               Filter: (batch = 31)
               Rows Removed by Filter: 300000
               Buffers: shared hit=1337
         ->  Seq Scan on scans c  (cost=0.00..5112.41 rows=1 width=4) (actual time=8.135..8.245 rows=2000 loops=2000)
               Filter: (batch = 31)
               Rows Removed by Filter: 300000
               Buffers: shared hit=2674000
# ...
 Execution Time: 16669.465 ms
# ...
execution time, 3 runs: min 16253.560 ms, median 16261.909 ms, max 16294.127 ms
# ...
 Aggregate  (cost=10253.47..10253.48 rows=1 width=8) (actual time=18.618..18.619 rows=1 loops=1)
   Buffers: shared hit=2674
   ->  Hash Join  (cost=5133.01..10253.44 rows=12 width=0) (actual time=18.212..18.538 rows=2000 loops=1)
         Hash Cond: (s.order_no = c.order_no)
         Buffers: shared hit=2674
         ->  Seq Scan on shipments s  (cost=0.00..5112.00 rows=2215 width=4) (actual time=9.201..9.312 rows=2000 loops=1)
               Filter: (batch = 31)
               Rows Removed by Filter: 300000
               Buffers: shared hit=1337
         ->  Hash  (cost=5112.00..5112.00 rows=1681 width=4) (actual time=8.987..8.987 rows=2000 loops=1)
               Buckets: 2048  Batches: 1  Memory Usage: 87kB
               Buffers: shared hit=1337
               ->  Seq Scan on scans c  (cost=0.00..5112.00 rows=1681 width=4) (actual time=8.708..8.826 rows=2000 loops=1)
                     Filter: (batch = 31)
                     Rows Removed by Filter: 300000
                     Buffers: shared hit=1337
# ...
 Execution Time: 18.692 ms
# ...
execution time, 3 runs: min 18.285 ms, median 18.302 ms, max 18.364 ms
```

The planner expects 1 row from each `batch = 31` filter and gets 2000. It picks
a nested loop, so the inner scan runs 2000 times and the join removes 3998000
rows. The median is 16261.909 ms. After ANALYZE it is a hash join that reads
each table once: 18.302 ms at the median, and 2674 buffers against 2675337.

The join estimate is still wrong: 12 rows expected, 2000 found. The planner
treats the batch filter as telling it nothing about which `order_no` values
match.

After a bulk load, run ANALYZE yourself. With default settings autovacuum
would not do it here: 2000 new rows are far below its analyze threshold of 50
plus 0.1 times 300000 rows, which is 30050 ([autovacuum settings][autovac]).
Past the threshold it still looks only once a minute by default, and queries
can run first.

### Step 10: columns that are not independent

In `addresses`, the city decides the country. The planner multiplies the two
selectivities as if it did not. Predict how far off the estimate is.

```bash
CITY="SELECT * FROM addresses WHERE country = 'country-7' AND city = 'city-47'"
```

```bash
sql app "EXPLAIN (ANALYZE, TIMING OFF) $CITY"
sql postgres "CREATE STATISTICS addresses_city_country (dependencies, mcv) ON country, city FROM addresses" "ANALYZE addresses"
sql app "EXPLAIN (ANALYZE, TIMING OFF) $CITY"
```

<!-- gate: output -->
```text
 Seq Scan on addresses  (cost=0.00..21370.00 rows=552 width=17) (actual rows=10000 loops=1)
   Filter: ((country = 'country-7'::text) AND (city = 'city-47'::text))
   Rows Removed by Filter: 990000
 Planning Time: 0.230 ms
 Execution Time: 53.474 ms
# ...
 Seq Scan on addresses  (cost=0.00..21370.00 rows=9400 width=17) (actual rows=10000 loops=1)
   Filter: ((country = 'country-7'::text) AND (city = 'city-47'::text))
   Rows Removed by Filter: 990000
 Planning Time: 0.408 ms
 Execution Time: 53.148 ms
```

The estimate moved from 552 to 9400 rows against 10000 real ones. The plan is
the same sequential scan, and the time barely moved: 53.474 ms before and
53.148 ms after, one run each. A better estimate matters when it changes a
join, an index choice or a memory size.

A statistics object covers columns of one table, so it would not repair the
join of step 9. The `dependencies` kind helps only equality and `IN` tests with
constants, not ranges or `LIKE`. The `mcv` kind stores common value
combinations ([planner statistics][stats]).

### Step 11: case 4, dead rows behind an old transaction

An UPDATE writes a new row version and leaves the old one. VACUUM removes the
old one only when no open snapshot might still read it. Measure the hot table
first.

```bash
READ_ALL="SELECT sum(qty) FROM inventory"
ONE="SELECT qty FROM inventory WHERE book_no = 500"
SIZE="SELECT pg_size_pretty(pg_table_size('inventory')) AS table_size, pg_size_pretty(pg_indexes_size('inventory')) AS index_size"
```

```bash
sql app "$SIZE"
spread "$READ_ALL"
plan "$ONE"
```

<!-- gate: output -->
```text
 table_size | index_size 
------------+------------
 12 MB      | 2208 kB
# ...
execution time, 3 runs: min 4.386 ms, median 4.387 ms, max 4.435 ms
# ...
 Index Scan using inventory_pkey on inventory  (cost=0.29..2.51 rows=1 width=4) (actual time=0.217..0.218 rows=1 loops=1)
   Index Cond: (book_no = 500)
   Buffers: shared hit=1 read=2
# ...
 Execution Time: 0.249 ms
```

This step is deliberate. The script then opens two sessions that stay idle
inside a transaction: `nightly-report`, at REPEATABLE READ, and
`idle-read-committed`, at the default level. Each runs one SELECT. Then pgbench
makes 400000 updates.

The script keeps this pgbench script in `CHURN`.

```sql
\set n random(1, 100000)
UPDATE inventory SET qty = qty + 1 WHERE book_no = :n;
```

Predict what VACUUM can remove, and what happens to the table and the queries.

```bash
printf '%s\n' "$CHURN" | bench churn.sql -U app -c 4 -j 2 -t 100000 | grep -E 'transactions actually|^tps'
sql postgres "VACUUM (VERBOSE) inventory" | grep -E 'tuples:|removable cutoff' | head -2   # the table; its TOAST table follows
sql app "$SIZE"
spread "$READ_ALL"
plan "$ONE"
```

<!-- gate: output -->
```text
number of transactions actually processed: 400000/400000
tps = 16636.811216 (without initial connection time)
tuples: 0 removed, 500000 remain, 400000 are dead but not yet removable
removable cutoff: 1120853, which was 400004 XIDs old when operation ended
 table_size | index_size 
------------+------------
 60 MB      | 8784 kB
# ...
execution time, 3 runs: min 14.472 ms, median 15.739 ms, max 16.023 ms
# ...
 Index Scan using inventory_pkey on inventory  (cost=0.42..2.64 rows=1 width=4) (actual time=0.041..0.041 rows=1 loops=1)
   Index Cond: (book_no = 500)
   Buffers: shared hit=10
# ...
 Execution Time: 0.089 ms
```

VACUUM removed nothing: 400000 dead row versions are not yet removable. The
table grew from 12 MB to 60 MB, the sum went from 4.387 ms to 15.739 ms at the
median, and the one-row lookup now touches 10 buffers where it touched 3.

To find the holder, sort sessions by the age of `backend_xmin`, the oldest
transaction ID their snapshot still needs, and of `backend_xid`, the
transaction ID of a session that has written ([monitoring statistics][monitor]).
`greatest` takes the older of the two and ignores a missing one. Predict which
of the two idle sessions has either.

```bash
sql plan_reader "SELECT application_name, state, age(backend_xmin) AS xmin_age, age(backend_xid) AS xid_age, date_trunc('second', now() - xact_start) AS open_for FROM pg_stat_activity WHERE datname = 'shop' AND xact_start IS NOT NULL AND pid <> pg_backend_pid() ORDER BY greatest(age(backend_xmin), age(backend_xid)) DESC NULLS LAST"
sql postgres "SELECT (SELECT count(*) FROM pg_prepared_xacts) AS prepared_transactions, (SELECT count(*) FROM pg_replication_slots) AS replication_slots"
sql postgres "SELECT pg_terminate_backend(pid) FROM pg_stat_activity WHERE application_name = 'nightly-report'"
sql postgres "VACUUM (VERBOSE) inventory" | grep -E 'tuples:|removable cutoff' | head -2   # the table; its TOAST table follows
sql app "$SIZE"
spread "$READ_ALL"
```

<!-- gate: output -->
```text
  application_name   |        state        | xmin_age | xid_age | open_for 
---------------------+---------------------+----------+---------+----------
 nightly-report      | idle in transaction |   400004 |         | 00:00:27
 idle-read-committed | idle in transaction |          |         | 00:00:27
(2 rows)

 prepared_transactions | replication_slots 
-----------------------+-------------------
                     0 |                 0
(1 row)

 pg_terminate_backend 
----------------------
 t
(1 row)

tuples: 400000 removed, 100000 remain, 0 are dead but not yet removable
removable cutoff: 1520857, which was 0 XIDs old when operation ended
 table_size | index_size 
------------+------------
 60 MB      | 8784 kB
(1 row)

execution time, 3 runs: min 8.017 ms, median 8.892 ms, max 9.116 ms
```

Only `nightly-report` has an `xmin_age`, 400004. A READ COMMITTED transaction
takes a snapshot per statement and holds none here between them, so "idle in
transaction" alone does not name the holder.

Read `xid_age` too. A session that wrote and then went idle keeps its
transaction ID, can show no `xmin_age`, and holds rows back all the same. A
sort on `xmin_age` alone would put it last. Old prepared transactions and
replication slots can also hold rows back ([routine vacuuming][vac]); both
counts are 0 here.

The lab ended the session as `postgres`. `pg_terminate_backend` is also
allowed to a member of the target's role or of `pg_signal_backend`, though only
a superuser can end a superuser's session ([admin functions][admin]).

The next VACUUM removed all 400000, and the file stayed at 60 MB. Plain VACUUM
makes space reusable and usually does not shrink the file. `VACUUM FULL`
rewrites the table under an ACCESS EXCLUSIVE lock, which blocks reads and
writes until it finishes ([routine vacuuming][vac]).

```bash
sql postgres "VACUUM FULL inventory" "ANALYZE inventory"
sql app "$SIZE"
spread "$READ_ALL"
```

<!-- gate: output -->
```text
 table_size | index_size 
------------+------------
 12 MB      | 2208 kB
(1 row)

execution time, 3 runs: min 4.934 ms, median 4.977 ms, max 5.007 ms
```

The guard against a repeat is `idle_in_transaction_session_timeout`, which ends
a session that stays idle in a transaction too long. It is 0, meaning off, by
default ([client settings][client]).

### Step 12: autovacuum for one hot table

Autovacuum vacuums a table when its dead rows pass a base of 50 plus 0.2 times
the row count ([autovacuum settings][autovac]). For 100000 rows that is 20050.
The lab resets this table's counters, then makes 10000 updates with the default
and 10000 more with a lower threshold for this table only: 1000 plus 0.01 times
the rows, or 2000. Predict the counters after each.

```bash
churn_small() { printf '%s\n' "$CHURN" | bench churn.sql -U app -c 2 -t 5000 >/dev/null; sleep 15; sql postgres "$STATS"; }
```

```bash
STATS="SELECT n_dead_tup, autovacuum_count FROM pg_stat_user_tables WHERE relname = 'inventory'"
```

```bash
sql postgres "$STATS"
churn_small
sql postgres "ALTER TABLE inventory SET (autovacuum_vacuum_scale_factor = 0.01, autovacuum_vacuum_threshold = 1000)"
churn_small
```

<!-- gate: output -->
```text
 n_dead_tup | autovacuum_count 
------------+------------------
          0 |                0
(1 row)

 n_dead_tup | autovacuum_count 
------------+------------------
       3088 |                0
(1 row)

 n_dead_tup | autovacuum_count 
------------+------------------
          0 |                1
(1 row)
```

With the defaults autovacuum did not run. Only 3088 dead rows are counted after
10000 updates, because HOT page pruning can remove old versions during normal
work ([HOT][hot]). Do not read 3088 as a rule. With the lower setting
autovacuum ran once and the count is 0. No setting helps while a holder exists,
so end the holder first.

### Step 13: one slow statement and a pool of 8

The catalog service caps its pgx pool at 8 connections
([repository.go][repo]). The lab sends a lookup by key every 20 ms, each with a
500 ms deadline, while 16 goroutines run `SELECT pg_sleep(2)` one after
another. The sleep stands in for any statement that holds a connection. Predict
what the lookups do, and what the server looks like meanwhile.

The script runs the load in the background and asks the server while all 8
connections are busy.

```bash
client plans -dsn "$DSN" pool >"$work/pool.out" 2>&1 &
```

```bash
sql plan_reader "SELECT state, wait_event, count(*), left(query, 30) AS query FROM pg_stat_activity WHERE application_name = 'plans' GROUP BY 1, 2, 4 ORDER BY 3 DESC"
sql app "SHOW max_connections"
printf '\\timing on\nSELECT title FROM books WHERE id = %s;\n' "'book-0000001'" | as app
docker stats --no-stream --format '{{.Name}} cpu {{.CPUPerc}}' p20-03-db
```

<!-- gate: output -->
```text
 state  | wait_event | count |        query        
--------+------------+-------+---------------------
 active | PgSleep    |     8 | SELECT pg_sleep($1)
(1 row)

 max_connections 
-----------------
 100
(1 row)

  title  
---------
 Title 1
(1 row)

Time: 0.644 ms
p20-03-db cpu 0.33%
```

```bash
cat "$work/pool.out"
```

<!-- gate: output -->
```text
phase: lookups alone
  ok 500  failed 0  p50 240µs  p99 560µs  acquires that waited 0  acquires given up 0  most connections in use 0
phase: slow statement shares the pool of 8
  ok 24  failed 476  p50 500.47ms  p99 501.07ms  acquires that waited 63  acquires given up 484  most connections in use 8
phase: slow statement has its own pool of 2
  ok 500  failed 0  p50 240µs  p99 420µs  acquires that waited 0  acquires given up 0  most connections in use 0
```

The server has room: 8 sessions in `PgSleep`, `max_connections` 100, CPU at
0.33%, and a psql lookup in 0.644 ms. The application is failing anyway. When
the slow statement shares the pool, 24 lookups succeed and 476 fail, with p99
at the 500 ms deadline. With its own pool of 2, 500 succeed and none fail.

The `acquires` counts belong to the pool, so in the second phase they include
the slow statement's own waits. "Waited" counts only acquires that waited and
then got a connection; those that gave up are counted separately. "Most
connections in use" is a sample taken between lookups, so 0 means each lookup
had finished by the next one.

Give slow work its own small pool, put a deadline on every call, and fix the
slow statement. If `MaxConns` is not set, pgx uses the greater of 4 and the CPU
count ([pgxpool][pgxpool]). The load is in [load.go][load]. Every replica's
pools add up on the server: see [10.05, step 8][c1005], and the Pooler in
[08.07][c0807].

### Step 14: what the reader role can see and do

`plan_reader` has `pg_read_all_stats` for the statistics views, and SELECT on
`books`, `orders` and `inventory` so that it can read their plans. It also gets
a `statement_timeout` of 5s. This is `roles.sql`:

```sql
-- Two roles, neither a superuser. The lab passes the password in PGPASSWORD, so
-- it is never written in a file or on a command line that the lab prints.
\getenv pw PGPASSWORD
CREATE EXTENSION pg_stat_statements;

-- The application: reads and writes its own rows, owns nothing.
CREATE ROLE app LOGIN PASSWORD :'pw';
GRANT SELECT, INSERT, UPDATE, DELETE ON books, orders, inventory TO app;

-- For a person who reads plans. pg_read_all_stats shows other roles' statement
-- text in pg_stat_activity and pg_stat_statements, which is sensitive by itself.
CREATE ROLE plan_reader LOGIN PASSWORD :'pw';
GRANT pg_read_all_stats TO plan_reader;
GRANT SELECT ON books, orders, inventory TO plan_reader;
-- A default, not a limit: the role can change it in its own session.
ALTER ROLE plan_reader SET statement_timeout = '5s';
```

`pg_read_all_stats` exposes other sessions' activity and statement text, so
treat it as a sensitive grant. Do not reach for a wider role. `pg_monitor` adds
`pg_read_all_settings` and `pg_stat_scan_tables`, and functions of the latter
can hold ACCESS SHARE locks for a long time. `pg_read_all_data` reads every
table ([predefined roles][roles]).

This step is deliberate: a sleep that is cancelled, and then the same sleep
after the session lifts its own limit.

```bash
sql plan_reader "SHOW statement_timeout" "SELECT pg_sleep(6)"
sql plan_reader "SET statement_timeout = 0" "SELECT pg_sleep(6)" "SELECT 'finished: the role setting was only a default' AS result"
```

<!-- gate: output -->
```text
 statement_timeout 
-------------------
 5s
(1 row)

ERROR:  canceling statement due to statement timeout
 pg_sleep 
----------
 
(1 row)

                    result                     
-----------------------------------------------
 finished: the role setting was only a default
(1 row)
```

The 5s is a default that the role can change, not a limit. Set a deadline in
the client as well. The documentation does not recommend setting
`statement_timeout` for every session in `postgresql.conf`
([client settings][client]).

Deliberate again: two refusals. An UPDATE needs the UPDATE privilege even to
be planned, so plan_reader cannot EXPLAIN a write, with or without ANALYZE.
Plan writes as the application's role, inside BEGIN and ROLLBACK when you add
ANALYZE. Reading a server file needs more than this role has.

```bash
sql plan_reader "EXPLAIN (ANALYZE, COSTS OFF) UPDATE orders SET total_cents = 0 WHERE id = 1"
sql plan_reader "SELECT pg_read_file('PG_VERSION')"
```

<!-- gate: output -->
```text
ERROR:  permission denied for table orders
ERROR:  permission denied for function pg_read_file
```

Statement text can hold data. The value below is invented for the lab.

```bash
sql app "SELECT count(*) FROM orders WHERE id = 1 AND note = 'patient 17 has diabetes'"
sql app "SELECT /* for patient 17, diabetes */ count(*) FROM books WHERE id = 'book-0000001'"
sql app "SET app.reason = 'patient 17 has diabetes'"
sql plan_reader "SELECT query FROM pg_stat_statements WHERE query ~ '(note =|patient|app.reason)' AND query !~ 'pg_stat' ORDER BY query"
```

<!-- gate: output -->
```text
 count 
-------
     0
(1 row)

 count 
-------
     1
(1 row)

                                  query                                  
-------------------------------------------------------------------------
 SELECT /* for patient 17, diabetes */ count(*) FROM books WHERE id = $1
 SELECT count(*) FROM orders WHERE id = $1 AND note = $2
 SET app.reason = 'patient 17 has diabetes'
(3 rows)
```

- The literal in the orders query became `$2`.
- A SQL comment is kept as written, with what is in it.
- The `SET` statement keeps its value in PostgreSQL 16. PostgreSQL 18 turns SET
  values into parameters in this view ([release notes][pg18]).

Passwords are the worst case, and the recorded run does not show it. In a check
on the same pinned image, a `CREATE ROLE` or `ALTER ROLE` with a `PASSWORD`
literal was kept as written, password included, and a role with
`pg_read_all_stats` could read it. Set passwords with psql's `\password`, which
sends a hash, or reset the statistics after provisioning.

Even literals that are normally replaced can show up, especially when the view
is evicting many entries ([pg_stat_statements][pgss]). Keep personal data out
of comments and SET values, send values as bind parameters, and control who can
read these views.

The last part of the run is the fifth query, in [Rebuild it](#rebuild-it).

Remove what `LAB_KEEP=1` kept when you are done with "Rebuild it":

```bash
docker rm -f p20-03-db
docker volume rm p20-03-data
docker network rm p20-03-net
docker rmi p20-03-plans
docker rmi postgres@sha256:e7642ac3e515e24afb33f63eb6a21f3326e4c0ae6110129f5ef206ee48502c93
```

## A triage table

Start from the symptom, run the first query, and change nothing until the output
says what is wrong. Wrap any statement that writes in BEGIN and ROLLBACK.

| Symptom | First query | Likely cause | Fix |
|---|---|---|---|
| You do not know which statement costs most | `pg_stat_statements`, sorted by `total_exec_time` | Nobody has measured | Fix the top entries, measure again |
| Deep pages slow down as the page number grows | EXPLAIN (ANALYZE, BUFFERS) on the page query | OFFSET computes every row it skips | A cursor on a unique key |
| Filter and sort are slow | EXPLAIN (ANALYZE, BUFFERS) on the query | No index, or columns in the wrong order | Equality columns first, then the sort column |
| Slow right after a bulk load | Estimated against actual rows | Statistics have not seen the new rows | ANALYZE the table |
| Estimate off on two columns that move together | EXPLAIN (ANALYZE) with both conditions | Conditions treated as independent | CREATE STATISTICS, then ANALYZE |
| Table grows and reads slow down | `pg_stat_activity` by `age(backend_xmin)` and `age(backend_xid)` | An old snapshot holds back cleanup | End it, set an idle timeout, tune that table's autovacuum |
| App times out while the database looks idle | Pool statistics, then `pg_stat_activity` for the app | Every connection is held by slow work | Deadlines, a separate pool, fix the slow statement |

## How it works under the hood

**Planner statistics.** ANALYZE samples a table and stores what it finds, and
the planner turns that into row estimates. With default settings autovacuum
analyzes a table after a base of 50 plus 0.1 times its rows has changed
([autovacuum settings][autovac]).

**MVCC.** An UPDATE leaves the old row version in place for any snapshot that
may still read it. VACUUM removes versions that no snapshot needs. One old
snapshot therefore holds back cleanup of row versions that it might still
read ([routine vacuuming][vac]).

**The visibility map.** VACUUM marks pages where every row is visible to all
transactions. A write clears the mark. An index-only scan trusts a marked page
and visits the table for the rest ([index-only scans][ios]).

**HOT.** When no indexed column changes and the page has room, the new version
goes on the same page with no new index entry ([HOT][hot]).

## Production notes

> **In production:** `pg_stat_statements` needs `shared_preload_libraries`,
> which takes a restart. Check how your provider sets it before you plan the
> change ([pg_stat_statements][pgss]).

> **In production:** the view has a fixed size, `pg_stat_statements.max`, 5000
> by default. Decide who reads it, when it is reset and how long copies of it
> are kept.

> **In production:** EXPLAIN ANALYZE costs one real execution. On a primary,
> run the plain EXPLAIN first, and measure heavy statements on a copy.

> **In production:** give each person their own login, so that activity can be
> traced to someone and revoked for one person.

## Cited, not run

The lab did not exercise these. Each rests on the source named.

- `idle_in_transaction_session_timeout` ending a session
  ([client settings][client]).
- Prepared transactions and replication slots holding back VACUUM
  ([routine vacuuming][vac]).
- `CREATE INDEX CONCURRENTLY`; [chapter 15.07][c1507c] runs it.
- Ending a session through `pg_signal_backend` ([admin functions][admin]).
- Literals left in `pg_stat_statements` under heavy eviction
  ([pg_stat_statements][pgss]).
- PostgreSQL 18: BUFFERS by default, fractional row counts, parameterized SET
  values and B-tree skip scan ([release notes][pg18]). Skip scan can change
  which index is useful, so plan again on the new version.
- A session that wrote and then went idle holding rows back
  ([routine vacuuming][vac]).
- A generic plan ignoring a partial index for `status = $1`
  ([partial indexes][partial]).

Not measured here: the write cost of each index on its own. Step 8 measures the
three together.

## Quick Reference

This chapter has no Kubernetes manifest. The helpers are in
[The helpers](#the-helpers), and the role in step 14.

```bash
# the costliest statements, as the reader role
sql plan_reader "SELECT calls, round(total_exec_time) AS total_ms, round(mean_exec_time::numeric, 2) AS mean_ms, round(max_exec_time) AS max_ms, left(query, 62) AS query FROM pg_stat_statements WHERE query LIKE 'SELECT%FROM %' ORDER BY total_exec_time DESC LIMIT 3"

# measure a write without keeping it
sql app "BEGIN" "EXPLAIN (ANALYZE, BUFFERS, COSTS OFF) UPDATE orders SET total_cents = total_cents + 500 WHERE id = 1" "ROLLBACK"

# a page by cursor instead of OFFSET
plan "SELECT id, title, author, isbn FROM books WHERE id > 'book-1900000' ORDER BY id LIMIT 50"

# refresh statistics, then teach the planner about two related columns
sql postgres "ANALYZE shipments, scans"
sql postgres "CREATE STATISTICS addresses_city_country (dependencies, mcv) ON country, city FROM addresses" "ANALYZE addresses"

# who holds back VACUUM
sql plan_reader "SELECT application_name, state, age(backend_xmin) AS xmin_age, age(backend_xid) AS xid_age, date_trunc('second', now() - xact_start) AS open_for FROM pg_stat_activity WHERE datname = 'shop' AND xact_start IS NOT NULL AND pid <> pg_backend_pid() ORDER BY greatest(age(backend_xmin), age(backend_xid)) DESC NULLS LAST"

# autovacuum sooner on one hot table
sql postgres "ALTER TABLE inventory SET (autovacuum_vacuum_scale_factor = 0.01, autovacuum_vacuum_threshold = 1000)"
```

Checklist:

- [ ] Each slow statement has a plan with BUFFERS before an index changes.
- [ ] Every measured write runs inside BEGIN and ROLLBACK.
- [ ] The plan reader is not a superuser and has no write grant.
- [ ] `pg_read_all_stats` goes only to those who need other sessions' text.
- [ ] Values travel as bind parameters, never in comments or SET.
- [ ] The application sets a deadline on every call.
- [ ] Pool size is set on purpose, and the wait counters are watched.
- [ ] Old `backend_xmin` and `backend_xid` values are alerted on or reviewed.

## Test your understanding

1. **Security.** `plan_reader` has a 5-second `statement_timeout` in its role
   settings. Can it run a ten-minute query?

   <details>
   <summary>Answer</summary>

   Yes. The setting is a default, and the session can change it with SET, as
   step 14 shows. A deadline enforced by the client does not depend on the
   session's settings.

   </details>

2. **Security.** Why is `pg_read_all_stats` a sensitive grant?

   <details>
   <summary>Answer</summary>

   It shows other sessions' activity and the statement text of other users in
   `pg_stat_activity` and `pg_stat_statements`. That text can hold values, in
   comments, SET statements and literals that were not replaced.

   </details>

3. **Loops.** A node reads `actual time=0.085..0.085 rows=1 loops=3`. How many
   rows did it return, and how much time did it take?

   <details>
   <summary>Answer</summary>

   Three rows, and about 0.255 ms. Both figures are averages per loop.

   </details>

4. **Cursor.** What goes wrong with a cursor on `created_at` alone?

   <details>
   <summary>Answer</summary>

   Rows can share a timestamp. A page boundary that falls among them can skip
   or repeat rows. Add a unique column to the sort and to the cursor.

   </details>

5. **VACUUM.** A VACUUM reports 400000 dead rows that are not yet removable.
   Two sessions are idle in transaction. How do you tell which one matters?

   <details>
   <summary>Answer</summary>

   Look for a large `age(backend_xmin)` or `age(backend_xid)` in
   `pg_stat_activity`. Only a session that holds a snapshot or a transaction ID
   can hold rows back; in the lab the READ COMMITTED session had neither.

   </details>

## Further reading

- Markus Winand, [Partial Results][winand], on paging with OFFSET and with a
  seek.
- PostgreSQL 16: [using EXPLAIN][using], [planner statistics][stats],
  [index-only scans][ios], [routine vacuuming][vac] and [monitoring
  statistics][monitor].
- [PostgreSQL 18 release notes][pg18].

## Rebuild it

A report counts and sums the orders created on one day, in UTC. It wraps the
column in an expression, which a plain index on `created_at` does not match.

```bash
cat full-guide/examples/services/postgres-plans/rebuild/slow.sql
```

Write a `fix.sql` (indexes, or nothing) and a `query.sql` (one SELECT) of your
own. Acceptance checks:

- the query returns the same rows as `slow.sql`
- it reads at most 1000 buffers

[`check.sh`][check] tests both inside a transaction that it rolls back. It runs
as the superuser against the database that `LAB_KEEP=1` kept, by which time the
lab has dropped its own indexes on `orders`.

```bash
bash full-guide/examples/services/postgres-plans/rebuild/check.sh
```

In the recorded run the files as shipped failed and the sealed answer passed.
The answer is base64 encoded under `rebuild/answer/`, so that you do not read it
by accident.

In the script, `$SRC` is `full-guide/examples/services/postgres-plans` and
`$work/answer` holds the decoded answer.

```bash
bash "$SRC/rebuild/check.sh"; echo "exit=$?"
bash "$SRC/rebuild/check.sh" "$work/answer"; echo "exit=$?"
```

<!-- gate: output -->
```text
SELECT count(*), sum(total_cents) FROM orders
WHERE date(created_at AT TIME ZONE 'UTC') = date '2025-06-01';
rows that differ from slow.sql: 0; buffers: 63063 (limit 1000)
FAIL
exit=1
rows that differ from slow.sql: 0; buffers: 635 (limit 1000)
PASS
exit=0
```

[p00-08]: ../00-foundations/08-security-foundations.md
[p05-02]: ../05-security/02-pod-security.md
[p01-01]: ../01-core-workloads/01-pods.md
[c2002]: 02-writes-that-stay-correct.md
[c0807]: ../08-day-2-operations/07-database-recovery-with-cloudnativepg.md
[c1005]: ../10-cloud-and-managed-kubernetes/05-cloud-storage-and-data.md
[c1507]: ../15-day-to-day-production-ops/07-rollback-playbook.md
[c1507c]: ../15-day-to-day-production-ops/07-rollback-playbook.md#5d-and-5e-concurrently-and-what-it-cannot-do
[repo]: ../examples/bookstore-platform/app/catalog/repository.go
[service]: ../examples/services/postgres-plans/repo.go
[load]: ../examples/services/postgres-plans/load.go
[check]: ../examples/services/postgres-plans/rebuild/check.sh
[transcript]: ../examples/security-lab/evidence/20-03.txt
[run]: https://github.com/abd-ulbasit/bookstore-kubernetes-guide/actions/runs/51418891928
[rerun]: https://github.com/abd-ulbasit/bookstore-kubernetes-guide/actions/runs/51496217982
[first]: https://github.com/abd-ulbasit/bookstore-kubernetes-guide/actions/runs/51403610493
[ver]: https://www.postgresql.org/support/versioning/
[using]: https://www.postgresql.org/docs/16/using-explain.html
[explain]: https://www.postgresql.org/docs/16/sql-explain.html
[limit]: https://www.postgresql.org/docs/16/queries-limit.html
[pgss]: https://www.postgresql.org/docs/16/pgstatstatements.html
[partial]: https://www.postgresql.org/docs/16/indexes-partial.html
[ios]: https://www.postgresql.org/docs/16/indexes-index-only-scans.html
[hot]: https://www.postgresql.org/docs/16/storage-hot.html
[stats]: https://www.postgresql.org/docs/16/planner-stats.html
[vac]: https://www.postgresql.org/docs/16/routine-vacuuming.html
[fpw]: https://www.postgresql.org/docs/16/runtime-config-wal.html
[autovac]: https://www.postgresql.org/docs/16/runtime-config-autovacuum.html
[client]: https://www.postgresql.org/docs/16/runtime-config-client.html
[monitor]: https://www.postgresql.org/docs/16/monitoring-stats.html
[roles]: https://www.postgresql.org/docs/16/predefined-roles.html
[admin]: https://www.postgresql.org/docs/16/functions-admin.html
[pg18]: https://www.postgresql.org/docs/18/release-18.html
[pgxpool]: https://pkg.go.dev/github.com/jackc/pgx/v5@v5.13.0/pgxpool
[winand]: https://use-the-index-luke.com/sql/partial-results
