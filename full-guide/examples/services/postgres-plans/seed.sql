-- The lab's data, generated inside the database. Every value comes from the row
-- number, so two runs hold the same rows. Run as a superuser on an empty database.

-- The catalog's table, as the catalog service creates it.
CREATE TABLE books (
  id     text PRIMARY KEY,
  title  text NOT NULL,
  author text NOT NULL,
  isbn   text NOT NULL UNIQUE
);
INSERT INTO books
SELECT 'book-' || to_char(g, 'FM0000000'), 'Title ' || g, 'Author ' || (g % 5000), 'isbn-' || g
FROM generate_series(1, 2000000) g;

-- 5,000,000 orders, one every 6 seconds. Customer 42 is a heavy buyer with every
-- 50th order; the rest are spread over 100,000 customers. 1 in 100 is pending.
CREATE TABLE orders (
  id          bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  customer_id int NOT NULL,
  status      text NOT NULL,
  created_at  timestamptz NOT NULL,
  total_cents int NOT NULL,
  note        text NOT NULL
);
INSERT INTO orders (customer_id, status, created_at, total_cents, note)
SELECT CASE WHEN g % 50 = 7 THEN 42 ELSE 1 + (hashint4(g) & 2147483647) % 100000 END,
       CASE WHEN g % 100 = 0 THEN 'pending' WHEN g % 100 <= 5 THEN 'cancelled' ELSE 'paid' END,
       timestamptz '2025-01-01 00:00:00+00' + g * interval '6 seconds',
       100 + g % 9000,
       'gift wrap: no; reference ' || g
FROM generate_series(1, 5000000) g;

-- A hot table for the vacuum case: few rows, updated all the time.
CREATE TABLE inventory (book_no int PRIMARY KEY, qty int NOT NULL, shelf text NOT NULL);
INSERT INTO inventory SELECT g, 100, repeat('x', 80) FROM generate_series(1, 100000) g;

VACUUM ANALYZE;
