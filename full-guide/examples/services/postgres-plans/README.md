# Query plans lab: code and SQL

Chapter 20.03. The lab script `../../security-lab/labs/20-03.sh` runs all of it.

- `seed.sql`, `roles.sql`: the data and the two non-superuser roles.
- `repo.go`, `load.go`, `cmd/plans`: the catalog's page query through a pgx
  pool, the cursor form, and the load that starves a pool of 8.
- `Dockerfile`: formats, vets and builds with the race detector into an image
  with no shell. The tests that
  need PostgreSQL run when `PLANS_TEST_DSN` is set.
- `rebuild/`: the fifth slow query. Run the lab with `LAB_KEEP=1`, edit
  `fix.sql` and `query.sql`, run `check.sh`. `answer/` holds a sealed answer,
  base64 encoded so you do not read it by accident.
